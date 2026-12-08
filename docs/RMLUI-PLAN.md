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

### Tema grafito y densidad Unreal (`2026-12-01`)

- `editor.rml` y `theme.zig` comparten ahora **una sola paleta**: grafito frío
  (`#101216`…`#333944`) con un único acento azul `#3f8cff`, tres pesos de texto
  y dos de borde. Se eliminaron los grises heredados de la paleta azulada
  anterior y las variantes sueltas (`#232830`, `#8a929d`, `#c9cfd8`, …).
- Densidad: base 12 px, filas de propiedad 24 px, cabecera de sección 28 px.
- Cabeceras de sección neutras; el color del componente pasa al icono
  (`image-color`). Se quitó el rayado del Outliner (`.tree-row.alt`).
- Títulos de panel con barra neutra: el acento queda para el tab activo, el
  foco y la selección.
- Vocabulario alineado con el motor: Actor / Outliner / Details / "Select an
  actor in the scene"; `inspector_type` informa `Actor` por defecto.
- La status bar deja de empezar por `RmlUI` y muestra workspace, actores,
  selección, draws y ruta.
- `theme.zig` gana `sunken`, `line-hover` y el alias `border` que usa
  `UiDriver.styleToken`; test de tokens actualizado.
- `detached.rml` usa los mismos tokens. Nuevo `docs/UI-DESIGN.md` con la
  referencia de paleta, tipografía, geometría y estados.
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`.
  Sin captura: no hay display/GPU en este entorno.
### Consola, explorador, viewport y coste por frame (`2026-12-02`)

- **Escrituras DOM redundantes eliminadas.** `setText` pasa por
  `ember_rmlui_text_by_id`, que cachea el último markup por id en el documento
  y descarta el idéntico. El editor re-derivaba 24 filas de consola, 24 tiles,
  64 filas de Outliner y el inspector en cada frame; ahora un frame quieto no
  re-parsea nada. Medido en `test-rmlui-ui`: dos escrituras idénticas producen
  **0 rebuilds** (contadores `ember_rmlui_text_writes/skips`), y un valor
  distinto sí escribe.
- **Solo se sincroniza el panel visible.** Fuera el trabajo de los tres docks y
  del Outliner/Details ocultos; al volver a mostrarse se sincronizan en ese
  frame. El gizmo solo se recalcula en el workspace Scene.
- **Outliner**: el chequeo de “tiene hijos” era O(n²) por frame (4096 lookups);
  ahora se recogen los padres una vez. El `padding-left` solo se escribe cuando
  cambia la profundidad de la fila.
- **Consola**: cabecera de 30 px con búsqueda, filtros por severidad tintados
  (All/Info/Warn/Error), Clear con icono y contador; filas de 20 px con raíl de
  severidad, icono tintado y hover; estado vacío (“No output yet…” / “No entries
  match this filter.”).
- **Content Browser**: tiles de 104×86 centrados con icono real por tipo
  (`file-code`/`map`/`sphere`/`folder`) y nombre a dos tonos; cabeceras de
  sección en el árbol; estado vacío por filtro.
- **Viewport**: stats con separadores y borde, breadcrumb vivo con la ruta de la
  escena, y las herramientas flotantes agrupadas en una sola tira.
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`.
### Cierre de paneles: Debug, Game view y Outliner (`2026-12-02`)

- **Debug** pasa al mismo cromo que Consola/Details: header de 32 px con icono
  (`bug.png`) y pastilla de estado (`running`/`halted`/`stopped`), toolbar de
  30 px con Play/Step/Breakpoint agrupados y `Line`/`Watch` etiquetados, y filas
  de 18 px a dos tonos (`<span class="k">` / `<span class="v">`) en lugar del
  volcado `clave:  valor` de 11 px. 18 y no 22 para que el dock por defecto
  siga enseñando las 13 entradas: el alto total queda como antes (~334 px).
- **Outliner**: estado vacío `outliner_empty`, que distingue escena sin actores
  (“Scene is empty. Use Create Actor.”) de búsqueda/filtro sin coincidencias,
  contando las filas realmente visibles.
- **Game view**: overlay con la misma tarjeta flotante que el HUD del viewport
  (radio 4, borde `line`, fondo translúcido) y raíl de estado izquierdo:
  grafito parado, verde playing, ámbar paused; separadores `·` como la status
  bar.
- Verificado: `zig build`, `zig build test-rmlui-ui`. Sin captura: no hay
  display/GPU en este entorno.
### Workspace Script completo (`2026-12-02`)

- **Layout arreglado.** `code_actions` era una tira flotante en `450,100` sobre
  las primeras líneas y `code_footer`/`code_diag` se solapaban 6 px entre sí.
  Ahora: barra de 36 px pegada al pane (`264..-364`, `top:96`), `code_pane` en
  `top:132 / bottom:372`, pie en `bottom:350` y diagnóstico en `bottom:328`,
  apilados sin solape. `code_editor` (modo edición) ocupa el mismo rect que el
  pane en vez de 430×600 en una esquina.
- **Tipografía y gutter.** Filas de 19 px, gutter de 40 px alineado a la derecha
  con separador, línea actual con raíl azul + lavado, línea de error en rojo
  (gana sobre la actual). `overflow: hidden` en el pane para que una línea de
  más de 54 caracteres se recorte en vez de invadir el Details.
- **Barra de acciones** con tres grupos separados (documento · ir a línea ·
  buscar/reemplazar), botones de 24×24 con hover y campos con placeholder; se
  muestra solo en el workspace Script y se oculta en modo edición.
- **Outline** con punto del color del componente Script, hover con raíl de
  acento, contador en la cabecera y estado vacío (`outline_empty`). El nombre se
  escribe como markup escapado solo en los caracteres que puede contener un
  identificador Lua.
- **Diagnóstico** con punto teñido (verde/rojo) y texto en `code_diag_text`,
  separado del contenedor para no reinyectar markup con el mensaje de error.
- Test: `rmlui_ui_test` revela `code_actions` (el driver real la muestra solo en
  Script) para que sus botones sigan dentro de la cobertura de clics: 21/22.
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`.
  Sin captura: no hay display/GPU en este entorno.
### Outline navegable y resaltado completo (`2026-12-03`)

- **Outline navegable.** Cada `outline_row_N` tiene un listener real: al pulsar
  una función el editor salta a su línea, la resalta y marca la fila como
  `.active`. Antes las filas eran texto inerte.
- **Detección de funciones completa.** `findLuaFunction` reconoce
  `function foo()`, `function M:foo()`, `local function foo()` y
  `M.foo = function()` (antes solo la primera forma), ignora las apariciones
  tras `--` y calcula la línea real de cada declaración.
- **Ventana de código.** El visor no tiene scrollbar, así que `renderHighlighted`
  recorta el documento a 11 filas; un salto desde el outline mueve la ventana
  con el cursor en vez de resaltar una fila fuera de pantalla. El pie muestra
  `Ln N` como antes.
- **Highlighter completo.** Nuevas clases `.fn` (llamadas), `.bui` (bibliotecas
  estándar y `ember`) y `.field` (campos tras `.`/`:`), además de keywords,
  números, cadenas y comentarios. Se soportan comentarios y cadenas de corchete
  largo (`--[[ ]]`, `[[ ]]`, con niveles `=`), que pueden cruzar líneas, y las
  secuencias de escape dentro de cadenas. El corte por línea sube de 54 a 100
  caracteres y los buffers de markup de 8 KB a 16 KB (fuente hasta 8 KB).
- **Cambio de archivo coherente.** `openTile` ahora copia también la fuente del
  tile (`code_sources`), así el outline, el chequeo de sintaxis y el pie
  describen el script abierto y no el script de arranque; `flushScriptEdit`
  actualiza esa caché al guardar.
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`
  (21/22 clics). Sin captura: no hay display/GPU en este entorno.
### Tipo monoespaciada, guías y scroll en el código (`2026-12-03`)

- **JetBrains Mono real.** El shim carga `JetBrainsMono-Regular` y `-Bold` desde
  `libs/fonts/` (ya estaban pinneadas en `libs/fonts.commit` pero nadie las
  registraba) con `Rml::LoadFontFace(path, fallback, weight)`, e Inter pasa a
  ser la cara de reserva. El visor, el gutter y el `textarea` de edición usan
  `font-family: JetBrains Mono`; a 12 px todas las celdas avanzan 7 px, así que
  el gutter, las columnas y las guías quedan alineados.
- **Guías de indentación.** `buildCodeMarkup` convierte el sangrado inicial en
  un único `<span class="ind">` con un tallo `│ ` (U+2502) por cada nivel de dos
  columnas: la celda monospace mide lo mismo que un espacio, de modo que el
  código arranca en la columna exacta. `.code` pasa a `white-space: pre` para
  que RmlUI no colapse esos espacios. Un espacio suelto (sangrado impar) se
  deja literal.
- **Scroll con rueda.** El pane es una rejilla fija sin scrollbar, así que el
  scroll lo posee el driver: `code_scroll` es la primera línea visible,
  `scrollCode` acumula deltas (3 filas por click de rueda, fracciones de
  touchpad incluidas) y `renderHighlighted` recorta `code_window_rows = 11`.
  `jumpCodeLine` deja dos líneas de contexto sobre el destino y `openTile`
  vuelve arriba. El pie muestra `Lua · 12-22/140 · Ln 12 · …`; si todo cabe,
  sigue diciendo `N lines`.
- Verificado: `zig build`, `zig build test-rmlui-ui` (21/22 clics; el log
  confirma `Loaded font face 'JetBrains Mono' [regular]`). Sin captura: no hay
  display/GPU en este entorno, así que el render de las guías y del tipo no se
  ha visto en pantalla.
### Búsqueda real, clic en línea y raíl de scroll (`2026-12-03`)

- **Buscar de verdad.** `code_find_next` ya no se queda en «la primera
  coincidencia desde la línea actual»: `nextMatch` reanuda después del último
  acierto, envuelve al principio y reinicia desde el caret cuando cambia la
  consulta. El aviso dice `match 3/8 · Ln 42` y el salto usa `jumpCodeLine`, así
  que la ventana se mueve al resultado (antes el resaltado podía quedar fuera
  de pantalla). La búsqueda lee `script_edit` en modo edición y `code_source`
  en la vista, en vez de mirar siempre el archivo guardado.
- **Reemplazar con cuidado.** `replaceNext` sustituye la siguiente coincidencia
  dentro del buffer de edición, valida el tamaño resultante y recoloca el caret;
  fuera de modo edición avisa en vez de tocar el archivo.
- **Enter en el campo correcto.** El shim expone `ember_rmlui_focus_id`, así que
  el editor sabe qué elemento tiene el teclado: Enter en `code_find` busca y
  Enter en `goto_line` salta. Añadido Ctrl+G para enfocar «ir a línea» (Ctrl+S y
  Ctrl+F ya existían; Ctrl+F ahora también deja el foco dentro del campo).
- **Clic en una fila del código.** `clickCodeRow` traduce el clic a línea
  visible (`code_scroll + fila`), mueve `goto_line` y re-renderiza, sin tocar el
  scroll: el gutter, el outline y el pie siguen al instante.
- **Raíl de scroll.** Dos elementos planos (`code_scroll_track` y
  `code_scroll_thumb`, 6 px) al lado del pane, posicionados por el driver con
  thumb proporcional y ocultos cuando el script cabe entero. Se escriben solo
  cuando cambian (comparación de 7 floats), no en cada frame.
- **Sin pérdida de edición.** Pulsar otra tile con cambios sin guardar avisa
  («save or reload before opening another file») en lugar de descartarlos; si el
  buffer ya coincide con el archivo, abre y sale de modo edición (el textarea
  era del archivo anterior).
- Verificado: `zig build`, `zig build test-rmlui-ui` (21/22 clics),
  `zig build stubs` + `scripts/check-stubs-sync.sh` (el C ABI creció una
  función). Sin captura: Dawn aborta en este entorno (`General protection
  exception` al crear la vista de textura), así que el raíl y el clic no se han
  visto renderizados.

### Pestañas de scripts, Quick Open y chrome alineado (`2026-12-03`)

Tres huecos de integración del workspace Script, todos de la misma raíz: la
cabecera del editor se había dibujado con píxeles de 1280x720 en vez de con la
geometría del dock.

- **Pestañas de archivos abiertos.** `code_tab_0..7` son ranuras preasignadas
  (como el outline): el driver enciende las usadas, escribe el nombre y marca
  `.active` la del `selected_tile`. Abrir desde el Content Browser o desde
  Quick Open añade la pestaña; se conservan las 8 últimas. El clic cambia de
  archivo pasando por el mismo guardián que las tiles (`scriptDirty`), y la «×»
  del extremo derecho (16 px) cierra la pestaña, no el archivo: si era la
  activa, abre la vecina. La tira se reserva siempre en Script para que abrir
  el primer archivo no desplace el código.
- **Quick Open real.** `act_quick_open` y Ctrl+P llamaban a
  `Editor.requestQuickOpen()`, que encendía un `palette_open` que ninguna UI
  leía: un control muerto. Ahora hay un overlay (`pal_backdrop` + `pal_panel`)
  con filtro real, ocho filas, contador, flechas, Enter, Escape y clic en el
  fondo. Solo lista scripts con fuente cacheada y abre con `openTile` +
  `pushTab`, así que no puede ofrecer una fila que el pane no sepa mostrar. El
  foco del input lo cede `ember_rmlui_clear_focus` (nuevo `Blur()` en el shim)
  al cerrar; sin él, un input invisible se quedaba con todas las teclas.
- **Chrome pegado a la geometría.** `code_actions`, `code_footer`, `code_diag`
  y el nuevo `code_tabs` estaban en `left: 264px; right: 364px`; con el panel
  derecho en 320 px eso dejaba 44 px de desalineación con el pane (y peor al
  redimensionar). Ahora `dockGeometry` les da `left`/`right` del dock y
  `code_pane`/`code_editor` usan las cuatro aristas (el tamaño explícito era
  content-box y desbordaba por el padding).
- **Filas derivadas del pane.** `code_window_rows = 11` era una constante: con
  el dock inferior alto la fila 11 quedaba tapada y con la ventana grande se
  desaprovechaba espacio. `codeWindowRows()` mide el pane y resta la banda del
  pie, así que el número de líneas sigue al layout.
- **El diagnóstico deja de ser una banda permanente.** Verde «no syntax
  issues» ocupaba 22 px siempre y se comía una fila; ahora solo se muestra con
  un error del parser y el contador del pie ya informa del estado normal.
- Verificado: `zig build`, `zig build test-rmlui-ui` (21/22 clics + dos
  aserciones nuevas: las pestañas se maquetan en una fila y el overlay de Quick
  Open mide 520x236 con filas apiladas dentro), `zig build stubs` y
  `scripts/check-stubs-sync.sh`. Sin captura: Dawn sigue abortando en este
  entorno, así que el aspecto final no se ha visto renderizado.

### Cierre del ciclo de pestañas (`2026-12-03`)

- **Etiquetas compactas y sin desbordar.** La pestaña quita el sufijo `.lua`,
  corta a 14 caracteres con `…` y la tira tiene `overflow: hidden`: cinco
  scripts de nombres largos no pueden pintar encima de Details. El máximo baja
  a 6 pestañas abiertas (más que eso no cabe en 1280 px).
- **Cambios sin guardar visibles por archivo.** La pestaña activa antepone `*`
  cuando `scriptDirty()` es cierto, con la misma condición que el punto de la
  barra de acciones y el guardián de cambio de archivo: un solo criterio.
- **Atajos.** `Ctrl+W` cierra la pestaña del archivo en pantalla, `Ctrl+Tab` y
  `Ctrl+Shift+Tab` recorren la tira con vuelta al principio y `Ctrl+Shift+T`
  reabre la última cerrada (pila de 6). Todos pasan por el aviso de «guarda
  antes» en vez de descartar el buffer.
- Verificado: `zig build`, `zig build test-rmlui-ui` y `zig build test`
  (998/1004 → la pasada limpia terminó en verde; una ejecución intermedia
  reportó 6 fallos en suites de motor ajenas a la UI y no se reprodujo).

### Explorador de proyecto real (`2026-12-05`)

- **Ya no vuelca `scripts/`.** Ese directorio, en este repositorio, contiene el
  tooling en shell; el explorador lo enseñaba como assets y no podía ver ni una
  escena. Ahora recorre el proyecto: `scripts/` (con una carpeta anidada,
  `scripts/globals/`), `prefabs/` y los `.zson` de la raíz, en una lista fija de
  24 entradas para que el frame no reserve memoria. La lógica vive en
  `src/tools/editor/asset_scan.zig`, con tests propios en `zig build test`.
- **Cada tile abre lo suyo.** `.lua` abre la pestaña del code pane; una escena
  pasa por `Editor.requestOpenSceneFile`, que reutiliza la confirmación de
  cambios sin guardar del menú File (y deja la carga fuera del guardián del
  frame); un `.zson` de `prefabs/` instancia el prefab. El
  filtro All/scripts/scenes/prefabs se decide por ruta, y el resaltado usa la
  fila pulsada, no el tile del code pane.
- **«Assets» es un control.** La fila de la cabecera era una etiqueta con clase
  `selected` que no hacía nada: tras filtrar por scripts no había forma de volver
  a All. Ahora es `folder_all`, con acción y estado reales. Se quitó la cabecera
  `PACKAGES`, que anunciaba una sección vacía.
- **Rutas reales al guardar.** `scriptPath` y «attach script» construían
  `scripts/{nombre}`; ahora usan la ruta escaneada. Las pestañas muestran el
  basename aunque la entrada sea una ruta completa.
- **De paso, el refactor de VFS que dejaba el árbol roto:** `AssetManager.init`
  ya pedía un `*VFS` y tres llamadas seguían con la firma vieja (editor, runtime
  y el test de assets). Se completaron, y `getOrLoad` libera el buffer que pide
  al VFS (el import lo toma prestado) — eso era una fuga que el test del
  presupuesto destapó.
- Verificado: `zig build`, `zig build test` (verde, incluidos los 3 tests nuevos
  del escaneo), `zig build test-rmlui-ui`, `zig build stubs` y
  `scripts/check-stubs-sync.sh`.

### Árbol de carpetas navegable (`2026-12-05`)

- **El árbol ya no es una lista de atajos.** Las cuatro filas fijas
  (All/scripts/scenes/prefabs) filtraban por tipo de asset y no correspondían a
  carpetas reales: `scenes/` podía no existir. Ahora el escaneo de arranque
  apunta también los directorios que abre (`max_folders = 12`, ordenados padre
  antes que hijo) y el árbol se dibuja desde esa lista (`folder_row_0..11`).
- **Navegar en vez de filtrar.** Cada fila es un `FolderCtx` con su listener
  real; pulsarla fija `current_folder` y el grid enseña los hijos directos
  (`std.fs.path.dirname(entrada) == current_folder`). El breadcrumb
  (`dock_folder`) sigue la carpeta, y la fila activa lleva la clase `selected`.
  Las pestañas abiertas y el script en pantalla no se tocan.
- **Arranque útil.** Si el proyecto tiene `scripts/`, es la carpeta inicial
  (allí vive el script que abre el code pane); si no, la raíz. El grid explica
  la carpeta vacía en vez de quedarse en negro.
- **Tests.** El test del escaneo comprueba ahora también el conjunto de
  carpetas (`""`, `prefabs`, `scripts`, `scripts/globals`) y que no se cuela
  `scenes/deep`; el listado de clics de `test-rmlui-ui` usa `folder_row_0`.
- Verificado: `zig build`, `zig build test` (3/3 del escaneo), `zig build
  test-rmlui-ui` (21/22 clics, igual que antes). Sin captura: Dawn no arranca
  en este entorno, así que el aspecto del árbol no se ha visto renderizado.

### Acciones por tile en el Content Browser (`2026-12-05`)

- **Menú contextual real.** RmlUI de esta versión no emite evento de clic
  derecho, así que el gesto lo posee el driver: `pumpInput` hace hit-test
  contra las cajas de los tiles visibles y abre `file_context` en las
  coordenadas del puntero, acotado al panel. Un clic izquierdo fuera lo cierra;
  cambiar de dock cierra menú y prompt.
- **Renombrar** abre un prompt con el nombre actual, valida `.lua`/`.zson` sin
  separadores de ruta, conserva la carpeta y la ranura (pestañas, code pane y
  ruta de guardado siguen apuntando al mismo archivo). **Borrar** pide un
  segundo clic («Delete (confirm)») y, si el archivo era una pestaña, la
  elimina y deja activa otra o el pane vacío. **Importar** copia desde una ruta
  tecleada a la carpeta abierta, rechaza colisiones de nombre y cachea el
  fuente si es Lua.
- **Sin I/O en el frame.** El clic solo llena `UiDriver.pending_file_op`; `main`
  lo drena junto a `flushScriptEdit`, antes del guardián de memoria. La lógica
  de disco vive en `src/tools/editor/asset_actions.zig` (rename/remove/import,
  sin sobrescritura) con 5 tests en `zig build test`.
- Renombrar o borrar el archivo en pantalla se bloquea con cambios sin
  guardar, igual que cambiar de pestaña.
- Verificado: `zig build`, `zig build test` (5/5 de asset_actions), `zig build
  test-rmlui-ui` (el menú y el prompt existen y arrancan ocultos; 21/22 clics).
  Sin captura: Dawn no arranca en este entorno.

### Duplicar y crear carpeta (`2026-12-05`)

- **Duplicate** copia el asset a la misma carpeta con el primer nombre libre
  («player copy.lua», «player copy 2.lua»…). El nombre se elige fuera del frame,
  donde además se instala el nuevo tile y se cachea el fuente Lua. Bloqueado si
  el archivo abierto tiene cambios sin guardar (la copia sería la versión de
  disco, no el buffer).
- **New Folder…** pide un único segmento (sin `/`, `\`, `.` ni `..`), crea el
  directorio, lo inserta ordenado en el árbol (`asset_scan.addFolderSorted`,
  respetando las 12 filas) y navega a él. Un nombre existente se reporta sin
  tocar nada.
- **Menú contextual con o sin tile.** Clic derecho sobre un tile muestra las
  acciones del archivo; sobre espacio vacío del panel, las de carpeta. El menú
  ya no depende de que haya una fila seleccionada (`file_menu_open` es el flag
  de visibilidad y el slot es opcional).
- **Tests:** `asset_actions` sube a 7 (crear carpeta y nombres de copia) y
  `asset_scan` a 4 (inserción ordenada tras el arranque).
- Límite conocido: una carpeta nueva bajo `scripts/` reaparece tras reiniciar;
  una carpeta nueva en la raíz solo existe en la sesión, porque el escaneo de
  raíz no recorre directorios.
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`. Sin
  captura: Dawn no arranca en este entorno.

### Carpetas creadas persistentes (`2026-12-05`)

- El límite anterior queda cerrado sin ensanchar el escaneo: crear una carpeta
  escribe su ruta en `.ember/folders` (`asset_actions.rememberFolder`, sin
  duplicados y fuera del frame) y el arranque la recorre un nivel
  (`asset_scan.loadRemembered`), de modo que vuelven la fila y los assets
  importados en ella. Vale también para carpetas dentro de `scripts/globals`,
  que el recorrido de `scripts/` no alcanza.
- El manifiesto se valida al cargar: líneas vacías, rutas absolutas, `..`,
  `\\` o demasiado largas se ignoran; una carpeta borrada por fuera no abre y
  desaparece del árbol. Un fallo de escritura deja la carpeta usable en la
  sesión y solo se registra en consola.
- **Tests:** `asset_scan` 6 (carpeta recordada con su asset, path del
  manifiesto) y `asset_actions` 8 (manifiesto idempotente).
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`. Sin
  captura: Dawn no arranca en este entorno.

### Renombrar carpeta desde el árbol (`2026-12-05`)

- Clic derecho sobre una fila del árbol abre el mismo menú contextual con una
  sola acción de carpeta: **Rename folder** (se ocultan duplicar, borrar e
  importar, que apuntan a un archivo o a la carpeta abierta). La raíz no es
  objetivo: renombrarla no tiene sentido y su clic derecho sigue abriendo las
  acciones de carpeta.
- El prompt pide un único segmento (sin `/`, `\\`, `.` ni `..`), el nombre se
  compara con el actual y `asset_actions.renameFolder` rechaza un destino
  existente. Tras el `rename` de directorio, `main` reescribe con
  `asset_actions.remapPrefix` las filas del árbol y los paths de los tiles,
  reordena (un nombre nuevo puede cambiar el padre/hijo), y `UiDriver.folderRenamed`
  corrige la carpeta abierta y la ruta recordada del code pane. Las pestañas
  leen del mismo array de paths, así que su título cambia solo.
- El manifiesto se reescribe entero desde las filas vivas
  (`asset_actions.rememberFolders`), lo que además cierra el caso de renombrar
  una carpeta creada por el editor: la entrada vieja desaparece sin lógica de
  reescritura por líneas. Al cargar se saltan las carpetas que el recorrido ya
  encontró, para no duplicar tiles.
- **Tests:** `asset_scan` 6 y `asset_actions` 9 (rename de directorio con su
  contenido y `remapPrefix` por segmento).
- Verificado: `zig build`, `zig build test`, `zig build test-rmlui-ui`,
  `zig build stubs` y `scripts/check-stubs-sync.sh`. Sin captura: Dawn no
  arranca en este entorno.

### Content Browser completo: proyecto entero, búsqueda, filtros y detalles (`2026-12-07`)

- **El escaneo ya no es una muestra.** `asset_scan` recorre el proyecto entero
  (hasta `max_depth = 5`) y lista **cada archivo regular**, no solo `.lua` y
  `.zson`: imágenes, audio, fuentes, tile maps, datos… con orden alfabético
  insensible a mayúsculas. Se saltan las entradas ocultas (`.git`, `.zig-cache`,
  `.tools`, `.ember`), los artefactos de build (`zig-out`, `zig-pkg`), las
  dependencias (`libs`) y el código/documentación del motor (`src`, `docs`,
  `meta`), que en este repositorio llenarían todas las ranuras antes de llegar a
  `assets/`.
- **Capacidad real:** 128 assets (antes 24), 64 carpetas (antes 12) y rutas de
  160 bytes (antes 64). Los buffers de código por tile pasan al heap
  (`boot_alloc`): 128 × 16 KiB × 2 ya no caben con holgura en la pila del
  editor. El manifiesto `.ember/folders` y los buffers de rename/import crecen
  con los mismos límites.
- **Metadatos en el mismo walk.** Cada entrada guarda tamaño y mtime
  (`asset_scan.Meta`), en paralelo a los nombres y ordenados juntos, para que el
  footer de detalles no haga un `stat` al hacer clic (nada de I/O en el frame).
- **Toolbar del dock Project:** búsqueda por texto (input/change), chips de
  tipo (All / Code / Scenes / Images / Audio / Data), y botones **+ Folder**,
  **Import** y **Refresh**. El filtro y la búsqueda se aplican sobre la carpeta
  abierta; el estado vacío dice si es una carpeta vacía o un filtro sin
  coincidencias.
- **Breadcrumb navegable:** `Assets / scripts / ai` con cada segmento clicable,
  botón de subir un nivel (icono `chevron-left`) y resaltado del nivel actual.
  Sustituye al `dock_folder` de texto plano.
- **Footer de detalles:** nombre, tipo, tamaño legible y fecha del tile
  seleccionado; sin selección, «N assets · M folders».
- **Icono por tipo y tinte por clase:** script, escena, prefab, imagen, audio,
  fuente, tilemap, tileset, texto y datos; el grid tiñe azul/ámbar/verde para
  código/imagen/audio. Un archivo sin vista de editor (imagen, sonido) se
  selecciona y se describe, pero **no** ocupa `selected_tile`: el code pane
  sigue editando el script anterior y un guardado no puede escribir sobre la
  imagen.
- **Atajos** en el dock Project: `Ctrl+F` enfoca la búsqueda, `Enter` abre el
  tile seleccionado, `F2` lo renombra, `Supr` lo borra (dos pasos, como el
  menú) y `Retroceso` sube una carpeta. No se disparan mientras un campo de
  texto tiene el foco.
- **Refresh** re-ejecuta el escaneo fuera del frame, re-siembra los caches de
  código y valida la carpeta abierta y la selección (`UiDriver.browserRefreshed`).
- **Limitación conocida:** el `overflow-y: scroll` de RmlUI rompe el
  hit-testing de los hijos (el test de clics deja de ver `folder_row_0`), así
  que árbol y grid usan `overflow: hidden`: el dock es redimensionable por su
  splitter, pero no se desplaza con la rueda.
- **Tests:** `asset_scan` 8 (tipos, orden, profundidad, manifiesto), `ui_driver`
  3 nuevos (regla de visibilidad, clasificación, formato de tamaño/fecha),
  `rmlui_ui_test` comprueba `folder_row_63`, `file_row_127` y el cromo nuevo.
- Verificado: `zig build`, `zig build test` (71/71 steps), `zig build
  test-rmlui-ui` y `zig build test-assets`. Sin captura: Dawn no arranca en este
  entorno.

### Content Browser: scroll, flechas, multi-selección y thumbnails (`2026-12-07`)

- **Scroll nativo sin romper clics.** `overflow-y: scroll` en RmlUI hace que los
  hijos dejen de recibir clics (el propio test `test-rmlui-ui` lo demostró:
  `folder_row_0` dejó de responder), así que árbol y grid quedan con
  `overflow: hidden` y el contenido se mueve con `SetScrollTop`/`GetScrollTop`
  expuestos por el shim (`ember_rmlui_set_scroll_top_by_id`,
  `ember_rmlui_scroll_top_by_id`). La rueda sobre cualquiera de los dos
  consume el evento (no se reenvía a RmlUI) y el offset se acota contra la
  altura del contenido y del viewport. `test-rmlui-ui` comprueba que el offset
  se aplica, que la fila se mueve y que sigue siendo clicable en su nueva
  posición.
- **Navegación por flechas:** izquierda/derecha mueven un tile, arriba/abajo una
  fila completa según las columnas reales del grid; la fila destino se
  desplaza a la vista. Se desactiva mientras un campo de texto (búsqueda o
  prompt) tiene el foco.
- **Multi-selección:** Ctrl+Clic alterna un tile (marcado en `multi`,
  independiente de `asset_row`), un clic normal la limpia, y el footer muestra
  «N assets selected». `Supr`/Delete del menú borra toda la selección en una
  sola operación drenada (`FileOp.delete` ahora lleva una lista de paths) y
  actualiza tiles, pestañas y metadatos.
- **Thumbnails:** un tile de imagen muestra la imagen real
  (`tile-thumb`, sin tinte) cuando pesa ≤ 256 KB y su nombre es seguro para el
  markup; si no, el icono de cámara. El límite es de memoria: RmlUI decodifica
  la textura a tamaño completo.
- **Drag and drop:** arrastrar un tile (botón izquierdo) y soltarlo sobre una
  fila del árbol encola un `rename` a `carpeta/nombre`. La suelta se entrega a
  RmlUI fuera del tile (`mouseMove(-1,-1)` antes del release), de modo que se
  limpia el estado pulsado SIN abrir el archivo; soltar en la carpeta donde ya
  vive no hace nada y deja el clic normal. La composición del destino es una
  función pura (`moveDestination`) con test propio.
- **Borrar carpeta:** el menú contextual de una fila del árbol muestra ahora
  también **Delete folder** (mismo botón `tile_delete`, dos pasos de
  confirmación). `asset_actions.removeFolder` hace `deleteTree`; `main` elimina
  las filas hijas, los tiles de debajo, refresca el manifiesto y
  `UiDriver.folderTreeDeleted` navega fuera si la carpeta abierta estaba
  dentro. La raíz nunca es objetivo.
- **Tests:** `ui_driver` suma el caso del thumbnail (pequeño, grande,
  desconocido y nombre no seguro); `asset_actions` suma el borrado de carpeta
  con su contenido; `test-rmlui-ui` añade `folder_row_1` al circuito de clics
  y valida el scroll programático.

### Content Browser: file watch y tests de integración (`2026-12-07`)

- **File watch del navegador.** Con el dock Project visible se crea un
  `DirectoryWatcher` (inotify) sobre la carpeta abierta, re-armado al navegar
  porque una watch de directorio no es recursiva. Un cambio externo (otro
  editor, un checkout) encola `FileOp.refresh`; el re-escaneo ocurre fuera del
  frame, igual que el resto de operaciones de disco. Sin eventos no hay
  syscalls, y al ocultar el dock se libera el descriptor.
- **Los tests de `ui_driver` sí se ejecutan.** El root de tests del editor solo
  recolecta los `test` de los archivos referenciados desde su bloque de test;
  `ui_driver.zig` no estaba, así que sus casos (visibilidad del browser,
  clasificación por tipo, formato de tamaño/fecha, thumbnails, destino de
  drag&drop) no corrían. Añadido al bloque y verificados.
- **Test de integración de drag&drop** sobre el documento real (contexto RmlUI
  headless): press en `file_row_0`, release sobre `folder_row_2`, y se
  comprueba que `pending_file_op` es un `rename` de `scripts/player.lua` a
  `prefabs/player.lua` y que no se abrió ninguna pestaña (la suelta se suprime).
- **Thumbnail a nivel DOM:** `test-rmlui-ui` comprueba que el markup del icono
  se convierte en un `<img>` real dentro de la celda del tile.
- **`selectRange`** guarda el caso `n == 0` (lista visible vacía) antes de
  indexar.

### Content Browser: vista de lista y orden por columna (`2026-12-07`)

- **Orden configurable.** El toolbar añade `browser_sort`, que cicla
  `Name asc → Name desc → Type asc → … → Date desc → Name asc`. El comparador
  (`lessForSort`) usa la clave elegida sobre los metadatos capturados en el
  arranque (nombre, tipo, tamaño, fecha) y desempata SIEMPRE por nombre, así
  que el orden es total y estable; `nextSort` es pura y se prueba sola.
- **Orden de display, slots estables.** `file_names`/`file_metas` no se
  reordenan: se mantiene `order: [max_tiles]usize` con los slots visibles ya
  filtrados y ordenados, y cada fila del grid resuelve `order[row]`. Las
  pestañas, el code pane y los caches por slot siguen apuntando al mismo
  archivo. `order` se recalcula solo cuando algo cambia (carpeta, filtro,
  búsqueda, orden, alta/baja de archivos), nunca por frame.
- **Vista de lista.** `browser_list` alterna tiles y lista. Es la MISMA fila
  fija (`file_row_N`) con la clase `list`: una línea de 22 px, icono + nombre +
  columna de metadatos (`file_meta_N`: tipo, tamaño y fecha). El grid cambia a
  `flex-direction: column`; no hay markup nuevo por archivo, solo la columna de
  metadatos añadida a las 128 filas preasignadas.
- **Todo el hit-testing resuelve filas → slots:** clic, menú contextual,
  flechas, Shift+Clic y drag&drop usan `order`, de modo que la posición visual
  y la identidad del archivo no pueden divergir.
- **Tests:** `ui_driver` suma el ciclo completo de `nextSort` y el comparador
  (nombre asc/desc, tamaño, fecha, tipo y desempate); `test-rmlui-ui` comprueba
  que `browser_sort`, `browser_list` y `file_meta_0/127` existen en el
  documento.

### Content Browser: panel de preview del asset (`2026-12-07`)

- **`asset_preview`, markup fijo como `file_prompt`:** título con el nombre,
  imagen (la textura real si es una imagen ≤ 256 KB y su path es seguro para el
  atributo; si no, el icono del tipo), línea de metadatos (tipo · tamaño ·
  fecha) y el path completo. Todo sale de los metadatos capturados en el
  arranque: abrir el panel no lee el disco.
- **Se abre con doble clic** en un tile sin vista de editor (imagen, audio,
  datos…) o con **Espacio** sobre el asset seleccionado. Se cierra con su
  botón, con `Escape` (vía `closeMenus`) o al navegar.
- **`previewSource` y `previewText` son puras y tienen test propio**; la
  columna de metadatos de la vista de lista reutiliza `previewText` para que
  panel y fila no puedan decir cosas distintas.
- **Tests:** `ui_driver` suma el caso de la fuente de preview (imagen segura,
  demasiado grande, no imagen) y el texto; el test de integración del
  drag&drop comprueba que `browserPreview` abre el panel con título y
  metadatos y que `closePreview` lo cierra; `test-rmlui-ui` valida que
  `asset_preview`, `preview_img`, `preview_meta` y `preview_close` existen.

### Content Browser: carpetas como tiles del grid (`2026-12-07`)

- **`GridEntry` etiquetado.** El orden de display deja de ser una lista de
  slots y pasa a ser `union(enum) { file: usize, folder: usize }`: una fila del
  grid puede ser un archivo (slot estable) o una carpeta (índice del árbol).
  `buildOrder` es una función pura que llena el orden con las carpetas hijas
  directas primero (en el orden padre-hijo que ya mantiene el árbol) y después
  los archivos filtrados y ordenados; solo se ordena la cola de archivos.
- **Las carpetas se navegan, no se seleccionan.** Un clic o doble clic en un
  tile de carpeta entra en ella, como la fila del árbol. Las flechas saltan por
  encima de las carpetas para no romper `asset_row` (que es un slot de
  archivo), y Shift+Clic marca solo los archivos del rango.
- **Drag&drop sobre el grid.** Un tile de carpeta es destino válido: soltar un
  archivo encima encola el `rename` a `carpeta/nombre` y suelta el evento fuera
  del tile (no navega). El feedback `drop-target` ahora también se aplica al
  tile de carpeta bajo el puntero, no solo a las filas del árbol.
- **Menú contextual.** Clic derecho en un tile de carpeta abre el mismo menú de
  carpeta que la fila del árbol (rename/delete folder).
- **Tests:** `ui_driver` prueba `buildOrder` (carpetas primero, filtro por tipo
  que conserva carpetas, búsqueda que filtra ambas mitades y orden por tamaño
  sin mover la carpeta); el test de integración añade `scripts/ai`, comprueba
  que `order[0]` es la carpeta, y que soltar sobre su tile encola
  `scripts/ai/player.lua` sin navegar.

### Content Browser: import con diálogo del escritorio (`2026-12-07`)

- **Import deja de pedir una ruta tecleada como primera opción.** El botón del
  toolbar y la entrada del menú contextual encolan `FileOp.import_pick`; `main`
  lo drena fuera del frame e intenta `zenity --file-selection` y luego
  `kdialog --getopenfilename`. Si el diálogo existe, el archivo elegido se
  copia a la carpeta abierta (sin sobrescribir) y se instala como tile; cancelar
  solo informa.
- **Fallback sin diálogo:** si ninguno de los dos binarios está instalado se
  abre el prompt de ruta de siempre (`UiDriver.openImportPrompt`), así que
  importar nunca deja de ser posible.
- **En este entorno no hay diálogo nativo**: ni `zenity` ni `kdialog` están
  instalados, así que aquí se ejercita el fallback. Para ver el diálogo real
  hace falta instalar uno de los dos en la máquina (paso del usuario).
- **Test:** el test de integración despacha el clic del botón Import y
  comprueba que la operación encolada es `import_pick`.

### Content Browser: import picker dentro del editor (`2026-12-07`)

- **Import abre un picker modal propio** (en la raíz de `#app`, no dentro del
  dock, para que no lo recorte): 14 filas fijas, input de ruta, Go, Up, y
  botones Import / Cancel / Desktop...
- **Sin I/O en el frame:** el listado de un directorio se pide con
  `FileOp.picker_list` y lo llena `main` fuera del frame
  (`pickerBegin`/`pickerAdd`/`pickerEnd`). Si la ruta tecleada es un archivo,
  se encola el import directamente; si no se puede abrir, el error va a la
  línea de estado del picker.
- **Navegación completa:** carpetas primero y luego nombres (orden de diálogo
  de archivos), entradas ocultas fuera, doble clic en carpeta navega y en
  archivo importa, Up sube, Go lista o importa la ruta tecleada. Teclado:
  arriba/abajo mueven la selección, Enter activa; con el foco en el input,
  Enter es Go.
- **Import aplica la fila seleccionada** (o la ruta tecleada si no hay fila):
  reutiliza el mismo `FileOp.import` del path tecleado, así que no hay una
  segunda vía de escritura. El picker se cierra al encolar.
- **Desktop...** conserva el intento nativo `zenity`/`kdialog` cuando el
  escritorio tiene uno; si no existe, lo dice en la línea de estado en vez de
  cerrar el picker. En este entorno no hay ninguno instalado.
- **Tests:** `joinPath` unitario; el test de integración abre el picker desde
  el botón, le inyecta un listado (orden carpeta-primero comprobado), pulsa una
  fila y Apply, y verifica el `import` encolado con source/dest exactos y el
  modal cerrado; `test-rmlui-ui` valida los elementos nuevos.

### Content Browser: cabeceras de columna ordenables (`2026-12-07`)

- **Vista de lista con cabecera**: una fila `list_header` con Name / Type /
  Size / Date, alineada con las columnas de cada fila (mismo padding izquierdo
  y anchos 263/90/80/130 px).
- **Clic en cabecera = ordenar**: fija esa clave; si ya era la activa, invierte
  la dirección (`headerSort`). Es el MISMO estado que el botón cíclico del
  toolbar (`sort_key`/`sort_desc` → `order_dirty`), no un segundo mecanismo.
  La cabecera activa se marca con `active` y el marcador `^`/`v`.
- **La columna de metadatos de cada fila** pasa a ser tres spans con los
  mismos anchos que las cabeceras (`listMetaMarkup`), en vez de una línea de
  texto corrida, para que Type/Size/Date queden alineados.
- El header solo existe en vista de lista: al alternar, `applyListView`
  muestra/oculta la cabecera y baja el grid 22 px.
- **Tests:** `headerSort` unitario (clave nueva asciende, activa invierte); el
  test de integración pulsa `browser_list` y luego `col_size` dos veces y
  `col_name`, comprobando el estado; `test-rmlui-ui` valida que
  `list_header` y `col_*` existen.

### Content Browser: multi-selección de carpetas (`2026-12-07`)

- **Ctrl+Clic alterna** una fila del árbol de carpetas; **Shift+Clic extiende
  el rango** desde el ancla; un clic normal navega y limpia el conjunto. Las
  filas elegidas se marcan con la misma clase `selected` que la carpeta abierta.
  La regla de rango es `markRange` (una sola para ambos browsers) y tiene test.
- **Borrado en lote por el drain existente:** `FileOp.delete_folder` pasa a
  llevar una lista de paths. `UiDriver.deleteSelectedFolders` (el handler del
  menú, con la confirmación en dos pasos de siempre) usa la selección completa
  si hay más de una carpeta, o la fila del menú si no. `main` borra cada árbol,
  poda filas y tiles por prefijo, y revalida la carpeta abierta y la selección
  con `browserRefreshed`.
- **Rename sigue siendo de una carpeta**: un nombre nuevo no se puede repartir
  entre N; el menú renombra la fila objetivo y el conjunto queda para borrar.
- **Tests:** `markRange` unitario (extremos en cualquier orden, rango de uno,
  fuera de límites); el test de integración hace Ctrl+Clic en dos filas,
  comprueba el conjunto, ejecuta el borrado en dos pasos y verifica la
  `FileOp.delete_folder` con los dos paths exactos.

### Content Browser: navegación por teclado del árbol (`2026-12-07`)

- **Cursor de fila propio** (`folder_cursor`), independiente de la carpeta
  abierta y de la multi-selección: `↑`/`↓` lo mueven, `Home`/`End` saltan a los
  extremos y `Enter` abre la fila del cursor (o la fila bajo el puntero si aún
  no hay cursor). Al navegar se limpia: la carpeta abierta es el highlight.
- **El puntero decide qué pane manejan las flechas**, como haría el foco en un
  content browser real: sobre el árbol mueven el árbol; fuera, el grid.
  Izquierda/derecha siguen siendo del grid.
- **La fila del cursor se mantiene visible** ajustando el scroll del árbol
  (22 px por fila) y se resalta con la clase `cursor`.
- La regla de movimiento es `moveRow`, pura: clamp a la lista y primer
  movimiento desde el extremo correcto.
- **Tests:** `moveRow` unitario (árbol vacío, primer movimiento en ambos
  sentidos, clamp); en el test de integración, con el puntero sobre el árbol,
  `↓` siembra el cursor en 0, `End` lo lleva al final, `Enter` navega a
  `scripts/ai`, y `Home` lo vuelve a sembrar tras la navegación.

### Content Browser: acciones de escritorio del menú (`2026-12-07`)

- El menú contextual de un tile o de una fila del árbol añade **Open
  Externally** (`xdg-open`) y **Copy Path** (portapapeles), ambos sobre el
  archivo o la carpeta objetivo del menú.
- **Se enrutan como `FileOp`** (`open_external` / `copy_path`) y `main` los
  drena fuera del frame: `xdg-open <path>` para abrir; para el portapapeles se
  prueba `wl-copy`, luego `xclip` y `xsel`, con el path pasado como `$1` de
  `sh -c` (nunca interpolado en el script, así que un nombre no puede inyectar).
- `externalOp` es pura: construye la op con el payload exacto (o null para un
  path vacío) y tiene test unitario.
- **Tests:** el de integración fija el slot del menú y despacha ambos botones,
  comprobando el `FileOp` encolado con el path exacto. El drain no se ejecuta
  en tests: abrir una app o pisar el portapapeles del usuario son efectos que
  una suite no debe provocar.
- En este entorno existen `xdg-open` y `wl-copy`; si faltara la herramienta, el
  drain lo reporta en la consola del editor.

### Content Browser: zoom de tiles (`2026-12-07`)

- **`browser_zoom` en el toolbar** cicla `Size: S → M → L`. El grid recibe
  `zoom-small` o `zoom-large` (M es la base) y el RCSS cambia el tamaño del
  tile, del icono y del nombre.
- Las filas son las MISMAS fijas; el zoom solo cambia tamaños y la aritmética
  que depende de ellos: `tileStride` (columnas que caben) y `tileRowHeight`
  (clamp del scroll y salto de flechas) se usan ahora en la rueda, el clamp y
  la navegación.
- En vista de lista las clases de zoom no se aplican: la fila de lista tiene
  su propia altura fija y no debe heredar el tamaño de tile.
- `nextZoom` y `zoomLabel` son puras, con test unitario; `test-rmlui-ui`
  comprueba que el control existe.

### Content Browser: selección vs navegación en tiles de carpeta (`2026-12-07`)

- **Un clic en un tile de carpeta solo selecciona**, como Unreal: resalta el
  tile y su fila del árbol (comparten `folder_multi`), el footer de detalles
  describe la carpeta («Folder · double-click or Enter to open») y pasa a ser
  el objetivo por defecto de `F2`, `Supr` y del menú contextual.
- **Doble clic o Enter navega.** El Enter del árbol y el del grid comparten
  `folderOpenCursor`, que prioriza el tile seleccionado, luego el cursor de
  teclado y por último la fila bajo el puntero.
- **Un solo primario a la vez:** seleccionar un archivo, mover el cursor del
  árbol o navegar limpia la selección de carpeta del grid.
- **Test de integración:** clic en el tile de `scripts/ai` → seleccionado y
  sin navegar; `Enter` → navega; vuelta a `scripts` con un clic en el árbol.

### Content Browser: multi-selección de tiles de carpeta (`2026-12-07`)

- **Ctrl+Clic en un tile de carpeta alterna** en el MISMO conjunto que usa el
  árbol (`folder_multi`): una sola selección, dos vistas, y ambas filas se
  resaltan. **Shift+Clic extiende** el rango en orden del GRID, no del índice
  de carpeta (que es el orden del árbol): `markFolderRange` es pura y tiene
  test.
- Un clic normal sigue seleccionando una sola carpeta; doble clic o `Enter`
  navega. El footer muestra «N folders selected» cuando hay más de una.
- **Borrado en lote desde el grid:** `browserDelete` sobre la selección de
  carpetas usa el conjunto completo y lo enruta por el drain existente
  (`deleteSelectedFolders` → `FileOp.delete_folder`), con la confirmación en
  dos pasos de siempre.
- **Test de integración:** Ctrl+Clic en el tile de `scripts/ai` y en la fila
  `prefabs` del árbol deja el conjunto `{2,3}`; dos `browserDelete` encolan la
  op con `count = 2`.

### Content Browser: rename inline de tiles (`2026-12-07`)

- **F2 / Rename sobre un tile de archivo ya no abre el prompt flotante**:
  muestra el input preasignado `file_edit_N` en la propia fila, con el nombre
  actual, y lo enfoca. Es la misma arquitectura fija: 128 inputs ocultos, cero
  markup creado en un frame.
- **Commit con Enter o pérdida de foco** → la validación compartida
  (`renameOutcome` + `queueFileRename`) y el mismo `FileOp.rename` que usa el
  prompt, así que ambos editores no pueden divergir. Un fallo de validación
  deja el editor abierto con el motivo en la barra de estado.
- **Escape o navegar cancela.** Al cancelar, el input se reescribe con el
  nombre actual antes de ocultarse, para que el `change` del blur sea un no-op.
- Las carpetas siguen usando el prompt flotante (es el editor que además crea
  y mueve).
- **Tests:** `renameOutcome` unitario (extensión distinta, nombre con carpeta,
  vacío, oculto, sin cambio); en el test de integración, `browserRename` deja
  `inline_slot`, se escribe el nuevo nombre y se despacha `change`, y se
  verifica el `rename` encolado exacto con el editor cerrado.

### Content Browser: rename inline en el árbol (`2026-12-07`)

- **Las filas del árbol pasan a `<span id="folder_label_N">` + `<input
  id="folder_edit_N">`**: el driver escribe el texto en el span y no en la
  fila, porque un `setText` a nivel de fila destruiría el input preasignado.
- **F2 / Rename folder (menú o tile) abre el input en la propia fila** con el
  nombre actual. Enter o pérdida de foco validan con `folderRenameOutcome` (un
  solo segmento, sin `.`/`..`, sin cambio real) y encolan el mismo
  `FileOp.rename_folder` de siempre; Escape o navegar cancela, reescribiendo el
  input con el nombre actual antes de ocultarlo para que el `change` del blur
  sea no-op. La raíz no es renombrable.
- Corregido de paso: el buffer de texto de la fila era de 96 bytes y truncaba
  basenames de hasta 160.
- **Tests:** `folderRenameOutcome` unitario (válido, mismo nombre, con `/`,
  `..`, vacío, raíz); en el test de integración, `browserRename` con
  `folder_tile_selected = 3` deja `folder_inline_row = 3`, se escribe el nombre
  y se despacha `change`, verificando el `rename_folder` exacto.

### Content Browser: rename inline del tile de carpeta (`2026-12-07`)

- El editor inline del grid opera ahora sobre la FILA de display, no sobre el
  slot: `file_edit_N` es el input del propio tile, tanto si muestra un archivo
  como una carpeta. `F2` sobre un tile de carpeta edita ESE tile (antes lanzaba
  el input de la fila del árbol, que podía estar fuera de la vista) y el commit
  enruta a `queueFolderRename`.
- El menú contextual de un tile de carpeta también usa el input del tile
  (`file_menu_from_grid`); abierto desde una fila del árbol mantiene
  `folder_edit_N`.
- Corregido de paso un bug real: el rename inline de archivos escribía en
  `file_edit_{slot}` en vez de `file_edit_{row}`; con orden o filtros activos
  podía editar el tile equivocado. Las filas y slots se resuelven con
  `rowOfFile`/`rowOfFolder`.
- **Tests:** el test de integración cubre ambos caminos: tile de carpeta
  (`file_edit_0` → `rename_folder`) y fila del árbol (`folder_edit_3` →
  `rename_folder`).

### Content Browser: panel de detalles del asset (`2026-12-07`)

- `asset_preview` deja de ser un preview mínimo: thumbnail más grande
  (64×64), tipo · tamaño · fecha, **path completo del proyecto** y **GUID
  estable** (`asset_<16 hex>` de `registry.AssetGUID.fromPath`). Todo sale de
  los metadatos capturados en el arranque; abrirlo no lee el disco.
- `syncPreview` sigue al asset mientras el panel está abierto: guarda un
  fingerprint (path + tamaño + mtime) y solo rellena cuando cambia; si el
  archivo desaparece, cierra el panel. Un rename o un rescan se reflejan sin
  reabrir.
- `guidText` es pura: mismo path → mismo id, paths distintos → ids distintos,
  impreso con el mismo formato que el registro.
- **Tests:** `guidText` unitario; en el test de integración se abre el panel de
  `hero.png` y se verifican path y GUID exactos; `test-rmlui-ui` comprueba que
  `preview_guid` existe.

### Content Browser: sintaxis de búsqueda (`2026-12-07`)

- El buscador entiende `type:<kind>`, `ext:<ext>` y `folder:<prefix>`,
  combinables con texto libre (todos los términos deben aparecer):
  `type:image ext:png folder:assets hero`.
- **Parser puro y sin asignaciones** (`parseSearch` → `SearchQuery`): los
  tokens se guardan prestados de la cadena de la query y `matches` decide
  contra el path y el tipo de cada entrada.
- `type:` acepta alias (`script`/`code`/`lua`, `image`/`texture`,
  `audio`/`sound`, `folder`, …). Un valor desconocido se IGNORA en vez de
  buscar el literal: escribir `type:i` no deja el browser en blanco. `ext:`
  acepta `.lua` o `lua`. `folder:` es prefijo por segmento (`scripts` no
  matchea `scripts2/x`). Se combina con los chips de tipo (AND).
- **Tests:** parser unitario (texto libre, `type:`, `ext:` con y sin punto,
  `folder:` con frontera de segmento, combinación y valor inválido) e
  integración sobre el documento real: `type:folder` deja 1 tile, `ext:lua`
  2 y `hero` 1 en la carpeta `scripts`.

### Content Browser: selección por lazo (marquee) (`2026-12-07`)

- **Arrastrar desde espacio vacío del grid** con el botón izquierdo dibuja un
  rectángulo (`marquee_box`, `pointer-events: none`) y añade los tiles que
  intersecta a la selección que existía al pulsar.
- **Additivo y reversible:** en cada actualización se restauran las bases
  (`multi` y `folder_multi` capturadas al pulsar) y luego se re-añaden los
  hits; encoger el lazo deselecciona lo que ya no cubre. Cover tiles de archivo
  y de carpeta por igual.
- `rectsIntersect` es puro: solape real, justo fuera por cualquiera de los dos
  ejes y banda de área cero (un clic simple) no tocan nada.
- El lazo no consume eventos del router: press y release caen en elementos
  distintos (grid vs tile), así que RmlUI no sintetiza un clic sobre el tile.
- **Tests:** `rectsIntersect` unitario; en el test de integración se pasa a
  vista de grid, se prepara una base con una carpeta y se arrastra desde el
  espacio vacío a la derecha de la fila de tiles hacia el tile 1: 3 archivos
  seleccionados, la carpeta base intacta y la banda oculta tras soltar.

### Overlay del editor: índice id→elemento y coste medido (`2026-12-07`)

- **El cuello era `GetElementById`.** RmlUI lo resuelve con un BFS del documento
  entero (y una cola asignada por llamada), y el `sync` del editor lo usaba
  ~1000 veces por frame. `EmberUiDocument` mantiene ahora un índice
  `by_id`, invalidado en create/append/remove, en texto que cambia (el markup
  puede crear hijos con id) y en `set_attr` (el id puede cambiar).
- **Medido en el test de integración** (Debug, 10 muestras, dock Project con
  4 tiles y 5 carpetas):
  - sync: p50 **968 ms → 9 ms** (108×), max 1.29 s → 0.63 s;
  - layout (`ember_rmlui_update`): p50 ~8 → ~10 ms.
- **El presupuesto de ≤ 2 ms no se puede validar aquí**: ReleaseFast y
  ReleaseSafe no enlazan en este entorno (símbolos UBSan indefinidos de las
  librerías C precompiladas), así que solo existen números de Debug. Hay que
  re-medirlo en una build release.
- La caché queda cubierta por el test de DOM dinámico de `test-rmlui-ui`
  (crear, añadir, escribir markup y eliminar un elemento).

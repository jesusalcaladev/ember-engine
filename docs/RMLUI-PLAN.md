# RMLUI — full game-UI replacement plan

**Status:** plan. The decision is made; nothing here is implemented yet.
**Replaces:** the M14 game UI — `UiCanvas`, `Label`, `UiButton`, `UiPanel`,
`UiProgressBar`, `UiLayout`, `ecs/ui_system.zig`, `render/ui_draw.zig`, and the
per-actor `ui.*` Lua bindings.
**Keeps:** Dear ImGui for the editor — docking, inspector, code editor, asset
browser, viewport overlay, debug tools, and every other editor surface.
**Owner milestone:** M14R — RmlUi game UI.
**Depends on:** M2 (renderer), M3 (Lua), M5 (editor), M6 (assets), M14 (retired
by this milestone).
**Consumers:** the runtime, exported games, the editor inspector/preview, the
asset pipeline, and the Lua API.

---

## 0. The decision

**RmlUi is the only game UI. ImGui is the only editor UI.** The boundary is
strict and must stay strict:

| Surface | Toolkit | Why |
|---|---|---|
| Shipped game UI — menus, HUD, dialogs, inventory, settings | **RmlUi** | Retained-mode documents, HTML/CSS-like authoring, hot reload, data bindings, focus navigation. A game developer can build a screen without writing a widget tree in Lua. |
| Editor chrome — inspector, docking, code editor, asset browser, viewport overlay, debug tools | **Dear ImGui** | Immediate-mode is the right shape for tools that are rebuilt every frame from editor state. The editor already depends on it, and it is not shipped in exported games. |

This is not a temporary coexistence plan. The end state is:

- **No `UiCanvas`/`Label`/`UiButton`/`UiPanel`/`UiProgressBar` in the game.**
- **No `ui_system` layout pass and no `ui_draw` sprite emission for game UI.**
- **No RmlUi widgets in the editor chrome.**
- **No ImGui widgets in the shipped game.**

A one-release migration window may keep the M14 path behind a build flag so
existing projects can move, but that path is removed at the end of the window.
The new default is RmlUi from the first commit of the migration.

---

## 1. Why this split is the right one

### 1.1 Game UI is a document problem

A game menu is a tree of boxes, text, images, states, and transitions. It is
authored by a designer, iterated hundreds of times, and often localized. That is
a document problem, not an immediate-mode problem. RmlUi gives it:

- `.rml` documents (HTML-like) and `.rcss` stylesheets (CSS2 subset + flexbox,
  animations, transitions, custom properties, media queries).
- Reusable templates and custom elements.
- Data bindings: a HUD value updates because the model changed, not because a
  Lua script walks a widget every frame.
- Focus navigation, text fields, scroll containers, tooltips, and tables that
  M14 explicitly deferred.
- Hot reload: edit `.rml`/`.rcss`, see the result without recompiling the game.

### 1.2 Editor UI is a tool problem

The editor inspector is rebuilt every frame from whatever the selection is. It
has docking, collapsing headers, drag-float widgets, a code editor, a viewport
overlay, and debug windows. ImGui is built for exactly that. Replacing it with a
retained-mode document engine would make the editor slower to build and worse to
use, and would force the editor's state into a second document model.

The editor should **consume** RmlUi only as a preview of the game's own UI. It
should never use RmlUi to draw its own panels.

### 1.3 What the game developer gets

The workflow becomes:

1. Create `ui/main_menu.rml` and `ui/main_menu.rcss`.
2. Add a `UiDocument` component to an actor, or spawn one from Lua.
3. Edit the document in the code editor or an external editor.
4. Hot reload shows the change in the viewport.
5. Wire events with `ui.on(...)` and bind values with `ui.set_variable(...)`.

No per-widget actor, no `ui.set_anchor`/`ui.set_offset`/`ui.set_size` boilerplate,
no recompiling for a color change, and no custom container code for a settings
screen. That is the “faster” the milestone is buying.

### 1.4 What the engine pays

This is a real dependency, not a free layer:

- RmlUi + FreeType are linked into every exported game.
- RmlUi updates and renders every visible document every frame.
- RmlUi allocates; the engine's zero-allocation frame rule still applies.
- RmlUi generates glyph atlas textures; the “no GPU creation in frame” rule
  still applies.
- RmlUi can issue many draw calls; the draw-call budget still applies.

The rest of this document is about paying those costs without weakening the
invariants in `spec.md`.

---

## 2. What “full replacement” means

Every M14 surface has a named replacement. Nothing is left “for later” unless it
is explicitly listed as out of scope.

| M14 surface | Replacement | Notes |
|---|---|---|
| `UiCanvas` (`virtual_w`, `virtual_h`, `scale_mode`, `layer_base`) | `UiViewport` component | One per scene. Maps the virtual resolution to the offscreen target. `layer_base` disappears: RmlUi documents are ordered by `UiDocument.layer`. |
| `UiLayout` (anchor, offset, size, pivot, margin, order, visible, interactive) | RCSS | Anchors become `position: absolute` + `left`/`right`/`top`/`bottom`, flexbox, `%`, `vw`/`vh`, `dp`. Paint order becomes `z-index`. Hit-testing becomes `pointer-events`. |
| `Label` | `<div>` / `<span>` text element | Font, color, alignment, wrapping, rich text from RCSS. |
| `UiButton` | `<button>` | Normal/hover/pressed/disabled states from RCSS. `id` is the event key. |
| `UiPanel` | `<div>` with background/border | Border radius, images, gradients, nine-patch decorators available as RCSS support grows. |
| `UiProgressBar` | Custom `<progressbar>` element or a `<div>` with a fill child | The engine registers a small custom element; the visual is RCSS. |
| `UiLayout.resolved` / `ui.rect` | `ui.rect(element)` | RmlUi resolves the box; the facade returns the absolute rect. |
| `ui.set_text` | `ui.set_text(element, text)` | Element-centric, not actor-centric. |
| `ui.set_font` / `ui.font_load` | `@font-face` in RCSS, plus `ui.load_font(path)` if a runtime font is genuinely needed | Prefer RCSS; fonts are load-time resources. |
| `ui.set_color` / `set_colors` / `set_border` | RCSS classes and custom properties | State styling is CSS, not four Lua calls. |
| `ui.set_anchor` / `set_offset` / `set_size` / `set_pivot` / `set_margin` / `set_order` | RCSS | Migration tool translates simple cases; complex layout is authored properly. |
| `ui.set_visible` / `set_interactive` / `set_enabled` | `ui.set_visible(element, bool)` / RCSS `pointer-events` / `disabled` | Buttons use the native `disabled` state. |
| `ui.measure` | `ui.measure(element, text)` | Implemented over a hidden RmlUi text element; used by migration shims and gameplay code that needs a size. |
| `ui.hovered` / `ui.pressed` | `ui.hovered(element)` / `ui.pressed(element)` | Queries, not state components. |
| `ui_pressed` signal | `ui.on(doc, element_id, "click", fn)` and a typed `UiEvent` signal | One event model for buttons, forms, and custom elements. |
| `ui_system.update` | `Rml::Context::Update(dt)` | Layout, hit-testing, focus, animations, data bindings. |
| `ui_draw.emit` | UI draw list + dedicated WebGPU pass | No more UI-as-sprite-instances. |
| Inspector editing of five components | Inspector editing of `UiViewport` + `UiDocument`; document preview/validate | The document itself is edited as `.rml`/`.rcss`, not as component fields. |
| `samples/ui-hud` | `samples/rml-ui` | Main menu + settings + HUD + pause. |
| `docs/reference/game-ui.md` | Rewritten for RmlUi | Old M14 doc archived or removed with the code. |

### 2.1 Explicitly out of scope for the replacement

These were not in M14 and are not required for parity. They are listed so nobody
assumes “full replacement” means “full browser”:

- World-space/diegetic UI. RmlUi is screen-space. If the game needs a label
  attached to a world entity, that stays a separate render feature.
- A visual RML/RCSS editor. The editor opens the files in the code editor (or an
  external editor) and previews them. It does not become a web design tool.
- A JavaScript runtime. RmlUi has no JS. Lua is the scripting language.
- Full CSS: no CSS grid (RmlUi supports flexbox, not grid), no web fonts beyond
  what FreeType loads, no browser APIs.
- Accessibility/screen readers, IME composition, and bidi/RTL are not v1
  requirements. They are called out as risks, not silently promised.
- Editor UI in RmlUi. The editor stays ImGui.

---

## 3. Architecture

```text
┌─────────────────────────────────────────────────────────────────────┐
│ Game code (Lua)                                                     │
│   ui.load / ui.show / ui.on / ui.set_text / ui.set_variable         │
└───────────────────────────────┬─────────────────────────────────────┘
                                │  engine facade + signals
┌───────────────────────────────▼─────────────────────────────────────┐
│ ECS                                                                 │
│   UiViewport (one per scene)   UiDocument (one per screen)          │
└───────────────────────────────┬─────────────────────────────────────┘
                                │
┌───────────────────────────────▼─────────────────────────────────────┐
│ RmlUi runtime (C++ shim, ABI C)                                     │
│   Context ── FileInterface   → Ember VFS                            │
│           ── SystemInterface → platform/time/log                    │
│           ── RenderInterface → geometry pool, texture registry,     │
│                                draw list (texture + scissor)         │
└───────────────────────────────┬─────────────────────────────────────┘
                                │  UiDrawList (plain C structs)
┌───────────────────────────────▼─────────────────────────────────────┐
│ Renderer                                                            │
│   UI batcher → WebGPU pipeline → offscreen target                   │
│   pass order: sprites → lights → post → UI → SMAA/blit              │
└───────────────────────────────┬─────────────────────────────────────┘
                                │
┌───────────────────────────────▼─────────────────────────────────────┐
│ Editor (ImGui only)                                                 │
│   viewport composites the offscreen target (game UI included)       │
│   inspector edits UiViewport/UiDocument; preview/validate documents │
└─────────────────────────────────────────────────────────────────────┘
```

### 3.1 Modules and boundaries

Two separate build modules, mirroring the existing `ui_mod` split:

- `src/engine/rmlui/` → `rmlui_mod`. C++ shim + Zig facade. Linked by the runtime
  and the editor's play-in-editor host. Never imported by ECS-only tests.
- `src/engine/ui/` → `ui_mod`. Dear ImGui. Linked only by the editor and the
  component gallery. Never imported by the runtime's game path.

The C++ shim follows the ImGui precedent:

- `ember_rmlui_shim.h` — opaque handles and plain C structs only.
- `ember_rmlui_shim.cpp` — owns `Rml::Context`, the interfaces, the geometry
  pool, the texture registry, and the draw list.
- Compile with Zig's C++ toolchain and `link_libcpp = true`, exactly like
  `ui_mod`. Do **not** link an RmlUi built with the system `libstdc++`: two C++
  runtimes in one binary is an ABI bug waiting to happen.
- `RMLUI_STATIC_LIB`, no samples/demos/tests/SVG/Lottie/debugger in the first
  cut. `RMLUI_LUA_BINDINGS=OFF` (the engine facade is the Lua API).

FreeType is C. It can be compiled in the same module or linked as a static
library; it has no C++ ABI constraint. Pin it in `libs/freetype.commit`.

### 3.2 One context, many documents

The engine has one window and one game viewport. Use **one RmlUi context** per
game viewport:

- Context dimensions = the offscreen target size (or the virtual size when a
  scale mode is active; see §5.1).
- Each `UiDocument` loads one `.rml` document into that context.
- Documents are shown/hidden, not recreated per frame.
- `UiDocument.layer` controls document order. The runtime enforces order with
  `Show`/`BringToFront` semantics; it does not rely on entity-slot order.
- A modal document blocks input to lower documents and to gameplay. The router
  queries the topmost modal before forwarding input.

If split-screen or multiple viewports arrive later, create one context per
viewport. Do not share a context across viewports with different dimensions.

### 3.3 Renderer integration

RmlUi renders into the **offscreen scene target**, not the swapchain. That is
what makes Play-in-editor work and what keeps the exported game's “always render
offscreen” rule intact.

Pass order:

```text
beginScene
  sprites
  GPU particles
  lights
endScene:
  post (bloom/fog/tonemap/tint/fade)
  UI pass          ← RmlUi draw list
  SMAA / blit to swapchain
present
editor overlay (ImGui, swapchain only)
```

Why after post:

- Fog, bloom, vignette, grain, and chromatic aberration are world effects. A
  menu must not be fogged or bloomed.
- `scene.tint` and the scene fade are full-screen effects that **should** affect
  the UI. The UI pass receives the same tint/fade values as the post pass, or a
  full-screen composite quad runs after the UI. The exact mechanism is a spike
  decision; the contract is “world post effects do not touch UI, screen
  tint/fade do.”
- SMAA runs after the UI, so text and rounded corners get the same edge
  treatment as the rest of the frame.

This requires a small change to `backend_dawn.zig`'s `endScene`: it already owns
the post chain and the SMAA/blit decision, so it is the right place to open a
`LoadOp_Load` pass on the final scene view (`post_view` when post ran,
`color_view` otherwise) and consume the UI draw list. If no document is visible,
the pass is skipped entirely and costs nothing.

New renderer surface:

- `ui.wgsl` pipeline:
  - vertex: `position: vec2<f32>`, `color: vec4<unorm8x4>`, `uv: vec2<f32>`;
  - uniform: target size, tint/fade;
  - texture + sampler; a 1×1 white texture for untextured geometry;
  - premultiplied alpha: `src = ONE`, `dst = ONE_MINUS_SRC_ALPHA`;
  - no depth;
  - dynamic scissor.
- `wgpuRenderPassEncoderSetScissorRect` in `webgpu.zig` (currently missing).
- `UiDrawList` in `render.zig`:
  - vertex/index data in a persistent buffer;
  - draw commands: `{ vertex_offset, index_offset, index_count, texture_id,
    scissor, translation }`;
  - stats: `ui_passes`, `ui_draw_calls`, `ui_upload_bytes`, `ui_vertices`,
    `ui_gpu_ms`.
- A `Replace` blend pipeline only if RmlUi's layer/filter features are enabled.
  Basic documents use the normal blend pipeline.

### 3.4 Geometry, textures, and batching

RmlUi 6.4 compiles geometry:

- `CompileGeometry(vertices, indices)` is called when an element's geometry is
  created or changes.
- `RenderGeometry(handle, translation, texture)` is called every frame for every
  visible piece.
- `ReleaseGeometry(handle)` is called when the element is destroyed or its
  geometry changes.

The shim owns the compiled data:

- `CompileGeometry` writes vertices/indices into a **preallocated GPU pool**.
  It does not create a buffer. A slot allocator with a free list hands out
  ranges. If the pool is full, the shim logs and returns 0; it never grows the
  pool inside a frame.
- `RenderGeometry` appends a draw command to the frame's `UiDrawList`. The
  translation is either baked into the copied vertices or passed as a per-draw
  uniform; the spike decides based on draw-call and upload measurements.
- `ReleaseGeometry` returns the slot to the free list. If a document is
  unloaded during a frame, the release is deferred to the next safe boundary.

Batching:

- Merge **consecutive** commands with the same texture, scissor, and translation
  into one draw. Do not reorder across state changes; document order is the
  z-order.
- A HUD made of one font atlas and one panel texture should collapse to a
  handful of draws.
- A full-screen menu with nested scissor regions may need more; measure and set
  the budget in §8.
- Do not use a global sort by texture: it breaks overlap.

Textures:

- `LoadTexture` (images) and `GenerateTexture` (font atlases) run at **load
  time**. The texture registry returns stable `u32` IDs; the backend creates the
  bind group when the ID is registered.
- The 1×1 white texture is created at boot.
- UV origin: RmlUi textures are bottom-left. Flip the rows when uploading, or
  flip V in the shader. Pick one and document it; do not mix conventions.
- Color: RmlUi byte colors are sRGB and premultiplied. Use the same target
  format and blend convention as the sprite pipeline; validate with a readback
  test.

### 3.5 Input and focus

RmlUi processes input before `Context::Update`:

- Mouse move/down/up/wheel → `ProcessMouseMove`/`ButtonDown`/`ButtonUp`/`Wheel`.
- Key down/up → `ProcessKeyDown`/`ProcessKeyUp`, mapped from GLFW to
  `Rml::Input::KeyIdentifier`.
- UTF-8 text → `ProcessTextInput`.
- Touch is out of scope for v1.

Router order:

1. If the editor's ImGui overlay owns the pointer/keyboard (a panel is focused,
   a modal editor window is open), ImGui consumes it. The game does not see it.
2. Otherwise, the topmost visible/modal RmlUi document gets the event.
3. If RmlUi does not consume it, gameplay gets it.
4. M14 is gone, so there is no third UI layer.

Capture queries for gameplay:

- `input.pointer_over_ui()` — true when RmlUi has an interactive element under
  the pointer, or a modal document is up.
- `input.keyboard_captured()` — true when a text field or a focusable RmlUi
  element owns the keyboard.

The current M14 order is gameplay → UI update → render, with capture published
for the next frame. Keep that shape initially: it avoids reordering the frame,
and a one-frame lag at 60 Hz is invisible for a pause menu. If the spike shows
that a click feels late, move input + `Context::Update` before gameplay and
accept that HUD values display one frame behind. Either way, document the choice.

### 3.6 Assets and hot reload

- `.rml` and `.rcss` are project assets, resolved through the VFS. A document's
  relative paths resolve against its own directory.
- `FileInterface` over VFS:
  - If the VFS exposes seekable handles, implement `Read`/`Seek`/`Tell`
    directly.
  - If it only exposes whole-file reads, load the file into memory at `Open` and
    serve reads from the buffer. RML/RCSS are small; this is fine.
- Fonts are loaded at boot or at document load via `@font-face`/`LoadFontFace`.
  Prewarm the glyph set before the frame loop.
- Images are loaded at document load through `LoadTexture`, decoded by the
  existing image path, uploaded once.
- Hot reload: watch `.rml`, `.rcss`, fonts, and images. In the editor, reload at
  a safe point outside the gameplay frame (or mark it editor-only and exempt
  from the exported budget). In an exported game, hot reload is off.
- A document reload may create/release GPU resources. Do it at a load boundary,
  not inside `Context::Update`/`Render` of a live frame.

### 3.7 Editor integration — ImGui only

The editor does **not** draw its chrome with RmlUi. It gets:

- Inspector fields for `UiViewport` and `UiDocument`.
- “Open document” / “Open stylesheet” buttons that open `.rml`/`.rcss` in the
  code editor (or the OS editor).
- “Validate” — load the document in a hidden RmlUi context and report parse
  errors in an ImGui panel.
- “Preview” — render the document into an offscreen texture and show it with
  `ImGui::Image`. This is a preview of game UI, not editor UI. It is allowed and
  useful.
- A document tree panel built with ImGui: list element IDs/classes, click to
  highlight in the preview. The tree data comes from RmlUi; the widgets are
  ImGui.
- Hot reload: the viewport preview updates when the files change.
- Play-in-editor: the game's offscreen target already contains the RmlUi UI; the
  editor composites it into the viewport. No extra work.

What the editor must **not** do:

- Use RmlUi for the inspector, docking, menus, or debug windows.
- Embed a second RmlUi context for editor chrome.
- Let RmlUi input steal events from an ImGui panel that has focus.

---

## 4. The hard parts

### 4.1 Allocations — the pool is mandatory

`spec.md` §3.1 and §10 forbid allocations in the frame loop. RmlUi uses STL
containers and FreeType allocates during glyph rasterization. “It only allocates
a little” is not an acceptable answer for a full replacement.

Plan:

- `src/engine/rmlui/ember_rmlui_config.h` replaces `<RmlUi/Config/Config.h>` and
  defines `Rml::Vector`, `Rml::String`, maps, sets, and smart-pointer helpers
  with `RmlAllocator<T>`.
- `RmlAllocator` routes to two arenas:
  - **persistent** — documents, styles, fonts, element trees. Sized at boot
    (start at 16 MB, tune).
  - **frame** — `Context::Update`/`Render` scratch, layout temporaries,
    per-frame vectors. Sized at boot (start at 4 MB), reset with O(1) at the end
    of the frame.
- The shim sets a mode flag around `LoadDocument` (persistent) and
  `Update`/`Render` (frame). The allocator asserts if the wrong arena is used.
- FreeType gets a custom `FT_Memory` backed by the persistent arena for faces
  and the frame arena for rasterization scratch.
- `std::function` and `std::make_shared` may still reach global `operator new`.
  Override `operator new/delete` in the RmlUi translation units to route by
  mode, or patch the few call sites. The spike measures which is needed.
- `RMLUI_NO_THIRDPARTY_CONTAINERS` may be preferable: the STL containers with
  custom allocators are easier to audit than robin_hood/flat_map internals.
  Measure the cost; correctness first.
- Debug instrumentation counts allocations per phase and asserts “no system
  malloc in frame.” In release, the arenas still enforce the cap; they do not
  fall back to the system allocator silently.

If the spike proves this is too invasive, the fallback is **not** “ignore the
spec.” The fallback is to narrow the feature or to document a measured,
bounded UI budget in `spec.md`. The default plan is the pool.

### 4.2 GPU textures — prewarm or defer

`GenerateTexture` is called when RmlUi needs a new font atlas page. If that
happens inside a frame, the engine has created a GPU texture in the forbidden
zone.

Plan:

- Prewarm at document load:
  - force a layout of every text element;
  - rasterize the configured character set (ASCII + project language ranges);
  - create all font atlas textures before the frame loop.
- Use a fixed-capacity font atlas policy. If a glyph is missing at runtime:
  - queue a texture/page request for the next load boundary, and
  - render a fallback glyph until it is ready.
- Images: `LoadTexture` only at document load. Dynamic `src` changes are
  load-time events, not per-frame events.
- Add a debug assert in the texture registry: `GenerateTexture`/`LoadTexture`
  during an active frame is a bug. In release, log and return 0 rather than
  creating the texture.
- Hot reload in the editor is the one exception, and it is editor-only.

### 4.3 Draw calls — batch, then budget

RmlUi compiles geometry, so the per-frame path is a list of handles, not a
re-upload of every vertex. The remaining risk is draw count:

- Merge consecutive draws with the same texture/scissor/translation.
- Use a font atlas so all text shares one texture.
- Keep scissor regions coarse; nested `overflow: hidden` is what multiplies
  them.
- Measure a realistic menu: main menu, settings with tabs, inventory grid,
  pause overlay. Record draw calls, scissor changes, upload bytes, CPU, GPU.

Budget proposal (to be confirmed by the spike):

- HUD: ≤ 16 UI draw calls.
- Full-screen menu: ≤ 32 UI draw calls.
- UI upload: ≤ 512 KB/frame in steady state (well under the 2 MB staging
  budget).
- UI CPU: ≤ 0.5 ms/frame on the reference machine for a 100-element screen.
- UI GPU: ≤ 1 ms/frame at 1080p on the reference iGPU.

The spec's §4 “≤ 32 draw calls typical” was written for the world. A full UI
replacement should either fit inside it or get an explicit UI addendum. Hiding
UI draws in a separate counter without a cap is not acceptable; the cap goes in
the spec and the bench.

### 4.4 C++ ABI — same libc++ as ImGui

The engine already links C++ for ImGui with Zig's `link_libcpp`. RmlUi must use
the same toolchain and standard library. Do not:

- build RmlUi with the system GCC/libstdc++ and link it into a libc++ binary;
- pass C++ types (`std::string`, `std::vector`, `Rml::String`) across the C ABI;
- let RmlUi headers leak into Zig modules that are not C++-aware.

Do:

- compile RmlUi and the shim in `rmlui_mod` with `.language = .cpp` and
  `link_libcpp = true`;
- keep the public shim header C-only (`extern "C"`, opaque pointers, fixed-width
  integers, plain structs);
- pin the RmlUi commit and the FreeType commit in `libs/*.commit`;
- add a build test that links a tiny C++ translation unit against the shim to
  catch ABI drift early.

### 4.5 Fonts — FreeType first, unify later

RmlUi's default font engine is FreeType. The engine's M14 path uses
`stb_truetype` and a preloaded ASCII atlas. A full replacement introduces a
second font path unless we do something about it.

Plan:

- Use FreeType for RmlUi in v1. It is battle-tested, supports the font effects
  RmlUi exposes, and avoids writing a custom `FontEngineInterface` before the
  UI even works.
- Keep `render/font.zig` only for non-UI text that still needs it (debug text,
  floating combat text, world-space labels). Audit its callers before deleting
  anything.
- Long-term, either:
  - move the remaining text to RmlUi/FreeType, or
  - implement a `Rml::FontEngineInterface` over `stb_truetype` to keep one font
    path.
- Do not claim visual parity between M14 and RmlUi during migration. Provide a
  default RCSS theme that approximates M14's colors/spacing, and accept that
  fonts/metrics will shift.

### 4.6 Web/WASM

RmlUi supports Emscripten, but the Web target has its own budgets: initial load
< 10 s, RAM ≤ 200 MB, no threads by default. FreeType + RmlUi add binary size
and memory.

Spike tasks:

- Compile RmlUi + FreeType for the Web target early, not at the end.
- Measure the `.wasm` size and the first-load time.
- Confirm `FileInterface` works with the Web VFS/fetch path.
- Confirm no threading assumptions in RmlUi/FreeType.
- If the size is unacceptable, consider `RMLUI_FONT_ENGINE=none` plus a custom
  font engine, or a reduced feature build. Do not discover this in phase 5.

---

## 5. New engine API

### 5.1 Components

Two components replace the five M14 components.

```zig
/// One per scene. Replaces UiCanvas.
pub const UiViewport = struct {
    virtual_w: f32 = 1280,
    virtual_h: f32 = 720,
    scale_mode: UiScaleMode = .fit, // pixel | fit | stretch
    dpi_scale: f32 = 1.0,
};

/// One per screen. Replaces the per-widget components.
pub const UiDocument = struct {
    path: InlinePath,          // ui/main_menu.rml
    visible: bool = true,
    layer: i16 = 0,            // paint order; higher is on top
    modal: bool = false,       // blocks lower documents and gameplay input
    consume_input: bool = true // pointer-events / router hint
};
```

- `UiViewport` is optional; a scene with no viewport uses the project default
  (1280×720, fit).
- `UiDocument` can be on any actor. Multiple documents per scene are normal:
  HUD, pause, settings, inventory.
- `layer` controls document order. Equal layers fall back to entity-slot order
  for determinism.
- `modal` is enforced twice: RmlUi's modal document and the engine's input
  router.
- `consume_input` maps to the root element's `pointer-events` and to the
  router's decision. A decorative HUD document can be click-through.
- The document path is an inline path (same pattern as `TileMapLayer.data_path`)
  or an asset GUID. Start with an inline path for hot reload and readability;
  add a GUID if the asset pipeline needs stable identity.
- `.zson` gets a schema version bump. Old scenes with M14 components fail with a
  clear “run `ember migrate-ui`” error, not a silent no-op.

### 5.2 Lua facade

The old per-actor `ui.*` API is replaced by a document/element API. It must cover
every M14 capability before the old bindings are removed.

```lua
-- Lifecycle
local hud = ui.load("ui/hud.rml")
ui.show(hud)
ui.hide(hud)
ui.unload(hud)

-- Elements
local score = ui.element(hud, "score")
ui.set_text(score, "1234")
ui.set_class(score, "low-health", hp < 20)
ui.set_style(score, "color", "#ff4444")
ui.set_attribute(score, "title", "Score")
ui.set_visible(score, true)

-- Events
ui.on(hud, "pause", "click", function(event)
  game.pause()
end)

-- Data bindings
ui.set_variable(hud, "score", score)
ui.set_variable(hud, "player_name", name)

-- Queries
local x, y, w, h = ui.rect(score)
local hovered = ui.hovered(score)
local focused = ui.focused(score)

-- Focus
ui.focus(score)
ui.blur(hud)
```

Rules:

- `ui.load` and `ui.unload` are load-time operations. Calling them from a
  per-frame behavior is allowed only if the runtime defers the work to a safe
  boundary; document the deferral.
- `ui.set_text`/`set_class`/`set_style`/`set_variable` are cheap state changes,
  not file reads.
- `ui.on` handlers run during `Context::Update`. They may change game state, but
  they must not load documents or create GPU resources synchronously.
- `ui.element` returns a stable handle. If the element is removed by a document
  reload, the handle becomes invalid and the facade returns an error, not a
  crash.
- No RmlUi types leak into Lua. No `ElementDocument`, no `Rml::String`, no
  `Rml::Vector`.
- The RmlUi Lua plugin stays off. If a project needs raw DOM access later, add
  an explicit `ui.raw` escape hatch behind a project setting; do not make it the
  default.

Keep for compatibility:

- `input.pointer_over_ui()` — fed by the RmlUi router.
- `input.keyboard_captured()` — new, for text fields and focus.
- `scene.tint*` — still applies to the composited frame; the UI pass honors it.

Remove with M14:

- `ui.set_anchor`, `set_offset`, `set_size`, `set_pivot`, `set_margin`,
  `set_order`, `set_font`, `set_color`, `set_colors`, `set_border`,
  `set_show_text`, `set_value`, `set_align`, `set_enabled`, `measure` in its
  old per-actor form, `rect`, `hovered`, `pressed`, `font_load` in its old form.
- `ui_pressed` signal. Replaced by `ui.on` and the typed `UiEvent`.

### 5.3 Signals

- RmlUi events are translated to engine signals at the shim boundary.
- Lua gets `ui.on(doc, element_id, event, fn)` for direct callbacks.
- Zig gets a typed bus:
  ```zig
  pub const UiEvent = struct {
      document: u32,
      element: u32,
      kind: UiEventKind, // click, change, submit, focus, blur, ...
  };
  ```
- A document load/unload emits `ui_loaded`/`ui_unloaded` so gameplay can react
  without polling.
- A modal open/close emits `ui_modal_changed` so gameplay can pause/resume.

### 5.4 Migration shim

For one release, provide `legacy_ui.lua` on top of the new API:

- Maps an actor's `Name` (or a `ui_id` field) to an element ID in a document.
- Reimplements the old setters as `ui.set_style`/`ui.set_text` calls.
- Emits the old `ui_pressed` signal from `ui.on(..., "click", ...)`.
- Logs a deprecation warning once per binding.

This is a Lua-level shim, not a second C++ UI system. It exists to buy migration
time, not to keep M14 alive.

---

## 6. Migration from M14

### 6.1 Compatibility window

- **Release N:** RmlUi is the default. M14 components still load behind
  `-Dlegacy_ui=true`; new projects cannot create them from the editor. Old
  `ui.*` bindings log deprecation warnings and forward to `legacy_ui.lua`.
- **Release N+1:** M14 code, components, bindings, docs, and samples are
  removed. `.zson` files containing M14 components fail with a migration error.
- The window is one release, not indefinite. The end state is one game UI
  system.

### 6.2 Converter

`ember migrate-ui <scene.zson>` (CLI) and an editor action:

- Reads the scene, finds `UiCanvas` and the four widget components.
- Emits `ui/<scene>.rml` and `ui/<scene>.rcss`.
- Replaces the components with a `UiViewport` and one `UiDocument`.
- Maps:
  - `UiCanvas.virtual_w/h/scale_mode` → `UiViewport`.
  - `UiLayout.anchor/offset/size/pivot/margin` → absolute positioning or
    flexbox, depending on the anchor preset.
  - `Label` → `<div class="label">` with `font`, `color`, `text-align`.
  - `UiButton` → `<button id="...">` with `:hover`/`:active`/`:disabled` rules
    from `color_normal/hover/pressed` and `text_color`.
  - `UiPanel` → `<div class="panel">` with background/border.
  - `UiProgressBar` → `<div class="bar"><div class="fill" style="width: ...">`.
- Reports unsupported cases (overlapping widgets with equal order, per-frame
  script-driven layout, text longer than 128 bytes) for manual migration.
- The converter is deterministic and tested against the `samples/ui-hud` scene.

### 6.3 Manual cases

These need human attention:

- A widget whose `resolved` rect is read by gameplay logic. Replace with
  `ui.rect(element)` and accept that the value is only valid after layout.
- A button that relies on the exact M14 press/release semantics. RmlUi's
  `click` event has the same “press and release on the same element” behavior;
  verify with a test.
- A HUD that depends on the M14 font atlas metrics. Re-style with RCSS and
  re-measure.
- A scene with more than 256 widgets (M14 clipped the tail). RmlUi has no such
  cap; remove the workaround.
- Text longer than 128 bytes. RmlUi has no inline cap; the converter can move it
  to a text node.

### 6.4 Removal checklist

- Delete `src/engine/ecs/components/ui.zig` and its registry entries.
- Delete `src/engine/ecs/ui_system.zig` and `src/engine/render/ui_draw.zig`.
- Delete the M14 `ui.*` bindings, metadata entries, tests, and docs.
- Delete `samples/ui-hud` or replace it with `samples/rml-ui`.
- Remove `UiCanvas`/`Label`/`UiButton`/`UiPanel`/`UiProgressBar` from the
  inspector, serializer, and `.zson` schema.
- Remove the M14 font-atlas path if no other system uses it.
- Update `docs/reference/game-ui.md`, `docs/reference/script-lua-api.md`,
  `docs/guides/first-game.md`, `ROADMAP.md`, and `spec.md`.
- Keep a migration note in the changelog and a clear error message in the
  `.zson` loader.

---

## 7. Phases

### Phase 0 — Feasibility spike (3–5 days)

The gate. No engine integration yet.

- Build RmlUi + FreeType on Linux with Zig's C++ toolchain and libc++.
- Render one static `.rml` document into an offscreen texture.
- Measure:
  - allocations per frame (custom `operator new` counters + `heaptrack`);
  - GPU textures created during update/render;
  - draw calls and scissor changes for a realistic menu;
  - `Update`/`Render` CPU, GPU time, RAM, binary size;
  - glyph prewarm cost.
- Attempt a Windows cross-compile and a Web/WASM compile.
- Decide:
  - allocator strategy (custom containers vs global new override vs both);
  - geometry strategy (per-draw translation uniform vs CPU bake);
  - draw-call budget.

**Exit criteria:** the build works on Linux; the allocation and texture counts
are understood; a realistic menu fits a plausible budget; Windows/Web are not
obviously blocked.

### Phase 1 — Core and renderer (1–2 weeks)

- Pin RmlUi and FreeType; add `libs/*.commit` and `DEPENDENCIES.md`.
- Add `rmlui_mod` to `build.zig` with the same libc++ settings as `ui_mod`.
- C ABI shim, custom config, allocator arenas, FreeType memory hooks.
- `FileInterface` over VFS, `SystemInterface` over platform/log/time.
- Geometry pool, texture registry, `UiDrawList`, UI pipeline, scissor bindings.
- UI pass inside `endScene`; stats; skip when no document is visible.
- One static document renders in the offscreen target and in Play-in-editor.

**Exit criteria:** no GPU object creation in frame; no system malloc in frame;
the static document renders correctly at 1080p; stats are visible.

### Phase 2 — Input, fonts, hot reload (1–2 weeks)

- GLFW → RmlUi key mapping; mouse, wheel, text input.
- Focus, modal stack, input router, `pointer_over_ui`, `keyboard_captured`.
- Font prewarm, atlas capacity, image loading, texture slots.
- Hot reload in the editor; validate/reload at a safe point.
- Readback test for text, scissor, and premultiplied alpha.

**Exit criteria:** a pause menu is fully usable with mouse and keyboard; input
does not leak to gameplay; no missing glyphs in the supported set; hot reload
works without a restart.

### Phase 3 — Engine API and Lua (1–2 weeks)

- `UiViewport` and `UiDocument` components, registry, serialization.
- `ui.load/show/hide/unload`, `ui.element`, `ui.set_*`, `ui.on`, `ui.focus`,
  `ui.rect`, `ui.hovered`, `ui.pressed`, `ui.measure`.
- `UiEvent` typed signal, `ui_loaded`/`ui_unloaded`, `ui_modal_changed`.
- `input.pointer_over_ui`, `input.keyboard_captured`.
- `samples/rml-ui` with main menu, settings, pause, HUD.
- Metadata and generated Lua stubs.

**Exit criteria:** a game can build the sample without touching C++ or RmlUi
types; the Lua API covers every M14 capability; docs and metadata are updated.

### Phase 4 — Parity and migration (1–2 weeks)

- Port `samples/ui-hud` to RmlUi or replace it with `samples/rml-ui`.
- Converter `ember migrate-ui`; tests against the old sample.
- `legacy_ui.lua` shim; deprecation warnings; `-Dlegacy_ui` build flag.
- Editor inspector for `UiViewport`/`UiDocument`, validate/preview/tree panels.
- Rewrite `docs/reference/game-ui.md`; add `docs/guides/migrate-m14-ui.md`.
- Update `ROADMAP.md` M14 status and `spec.md` budgets.

**Exit criteria:** every M14 feature has a documented RmlUi equivalent; the
converter handles the sample; the old path is deprecated but still works for one
release.

### Phase 5 — Removal and hardening (1–2 weeks)

- Remove M14 components, system, draw path, bindings, tests, docs, sample.
- `.zson` schema bump; clear migration error.
- Windows and Web builds; size/RAM/first-load measurements.
- Final bench: HUD, menu, inventory; allocations, draw calls, CPU/GPU.
- Final docs: supported RCSS subset, limitations, performance guide.

**Exit criteria:** M14 is gone; all three targets build and run the sample;
`zig build test` and `zig build bench` pass; the spec has UI budgets; docs are
complete.

Total: **6–10 weeks** for one experienced engineer, with the spike as the gate.
The range is wide because the allocator and Web target are the unknowns.

---

## 8. Budgets and spec changes

The replacement is not done until the budgets are explicit. Proposed changes:

| Spec | Current | Change |
|---|---|---|
| §3.1 zero allocations | per-frame arena, assert in debug | UI allocations come from the persistent/frame UI arenas; no system allocator in frame; assert in debug. |
| §4 draw calls | ≤ 32 typical, ≤ 64 with lights/GI | Add UI budget: ≤ 16 HUD, ≤ 32 full-screen menu, counted separately from the world; total GPU frame still ≤ 6 ms. |
| §4 staging uploads | ≤ 2 MB/frame | Add UI sub-budget: ≤ 512 KB/frame steady state; document load is outside the steady-state budget. |
| §3.6/§10 GPU creation | only at load; assert in frame | UI textures/geometry are created at load; `GenerateTexture`/`LoadTexture` in frame is an assert/log. |
| M14 criteria | 200 labels in 1 draw; button fires Lua callback | 200 labels in ≤ 2 draws (batched); a button fires a Lua callback; 3 resolutions; no input leak. |

The UI pass itself is a new render pass. Count it in `ui_passes`, not in the
world's draw calls, but keep the total GPU frame budget honest.

---

## 9. Tests and benchmarks

### Unit tests

- Allocator: persistent vs frame routing; no system malloc in frame; arena
  reset; overflow behavior.
- Geometry pool: compile/release/reuse; no GPU creation in frame; slot
  exhaustion.
- Draw-list batching: order preserved; state changes flush; scissor/texture
  runs.
- `FileInterface`: path resolution, read/seek, missing files.
- Key mapping: GLFW → RmlUi for letters, digits, arrows, modifiers, function
  keys.
- Lua facade: load/show/hide, set_text, set_class, on/click, invalid handles.
- `.zson`: `UiViewport`/`UiDocument` round-trip; old M14 scene error message.
- Converter: old sample → expected RML/RCSS; deterministic output.

### GPU tests

- Render a simple document offscreen and read back:
  - text is visible and correctly oriented (UV flip);
  - premultiplied alpha blends correctly;
  - scissor clips;
  - a colored panel matches the expected pixel.
- Render the same document at 1280×720, 1920×1080, and an ultrawide size;
  check anchoring and scale modes.

### Benchmarks

Add a UI scene to `zig build bench`:

- HUD: 100 labels, 4 panels, 2 bars, one font atlas.
- Menu: 100 elements, nested flexbox, 3 tabs, 10 buttons, images.
- Inventory: 50 slots, scroll container, tooltips.

Measure:

- `ui_update_ms`, `ui_render_ms`, `ui_gpu_ms`;
- `ui_draw_calls`, `ui_passes`, `ui_vertices`;
- `ui_upload_bytes`;
- allocations per frame (must be 0 system allocations);
- GPU textures created per frame (must be 0).

CI gate: no regression > 5% on the UI scene, same as the rest of the bench suite.

---

## 10. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| RmlUi allocations in frame | Violates §3.1; frame spikes | Custom arenas + `operator new` routing; spike first; assert in debug. |
| Glyph textures created in frame | Violates §10; stutter | Prewarm + fixed atlas + deferred load queue; assert. |
| Draw calls exceed budget | §4 regression | Run-length batching, font atlas, coarse scissor; explicit UI budget. |
| C++ ABI mismatch | Link/runtime corruption | Same Zig clang/libc++ as ImGui; C-only shim; pin commits. |
| Every game pays RmlUi + FreeType | Binary size, RAM, CPU | Lazy context creation; skip UI pass when no document; measure Web early. |
| M14 migration breaks projects | Adoption friction | Converter, one-release compatibility flag, migration guide, clear errors. |
| Editor workflow is worse than per-field inspector | Developers reject the feature | Validate/preview/tree panels in ImGui; open-in-code-editor; hot reload. |
| Visual/performance parity with M14 | Surprises in existing games | Default RCSS theme; migration guide; bench old vs new. |
| Font path duplication | Inconsistent text | FreeType for RmlUi; audit stb_truetype callers; unify later. |
| Web/WASM size/load | M10 budget | Spike Web early; consider custom font engine or reduced build. |
| Localization/RTL/IME | Limited markets | Document limitations; spike if required; do not promise v1. |
| World-space UI loss | Games that need diegetic labels | Keep a separate world-space text feature; RmlUi is screen-space. |
| Spec drift | “Temporary” exceptions become permanent | Put UI budgets in `spec.md`; bench in CI; remove M14 on schedule. |

---

## 11. Definition of done

- A new project can build a main menu, settings screen, pause overlay, and HUD
  entirely in `.rml`/`.rcss` + Lua, with no M14 components.
- `samples/rml-ui` runs on Linux, Windows, and Web.
- Hot reload works in the editor.
- `UiViewport` and `UiDocument` are serialized in `.zson`; old M14 scenes fail
  with a migration message.
- `ember migrate-ui` converts the old `samples/ui-hud` scene deterministically.
- `zig build test` and `zig build bench` pass; UI allocations and GPU texture
  creation are zero in frame; UI draw calls and uploads are within budget.
- M14 components, `ui_system`, `ui_draw`, old `ui.*` bindings, tests, docs, and
  samples are removed.
- The editor inspector edits `UiViewport`/`UiDocument`; validate/preview/tree
  panels work; no RmlUi is used for editor chrome.
- `docs/reference/game-ui.md`, `docs/reference/script-lua-api.md`,
  `docs/guides/first-game.md`, `ROADMAP.md`, and `spec.md` are updated.
- `DEPENDENCIES.md` and the license bundle include RmlUi (MIT) and FreeType
  (FTL).

---

## 12. Open questions for the spike

These are implementation choices, not reasons to reopen the decision:

1. **Allocator:** custom RmlUi containers only, or also a global `operator new`
   override? Does `RMLUI_NO_THIRDPARTY_CONTAINERS` help or hurt?
2. **Geometry:** per-draw translation uniform, CPU-baked translation, or a
   storage buffer indexed by `firstInstance`?
3. **Draw budget:** separate UI budget, or fit UI inside the world's 32?
4. **Fonts:** FreeType for v1, or invest in a custom `stb_truetype` engine now?
5. **Migration:** converter + one-release flag, or a hard cut with a migration
   guide only?
6. **Web:** does RmlUi + FreeType fit the initial-load and RAM budgets?
7. **World-space UI:** keep a separate text path, or defer the feature
   entirely?
8. **Localization:** which languages are in scope for v1? RTL/IME may need a
   different font/shaping strategy.

# `src/engine/rmlui` — `rmlui_mod`, the ONE UI toolkit

RmlUI everywhere. This module is the **only** place that may name RmlUI C++
types. Nothing above it (`ember.ui`, editor panels, game UI, Lua bindings,
renderer) sees `Rml::*`.

## Layout

```
ember_rmlui_shim.h      C ABI only: opaque handles, POD structs. No C++.
ember_rmlui_shim.cpp    Owns Rml::Context(s), interfaces, pools, draw list.
ember_rmlui_config.h    Custom Rml::Vector/String + RmlAllocator (not yet built).
facade.zig              Zig `ember.ui` (typed; no RmlUI leaks) — planned.
render_wgpu.zig         RmlUI RenderInterface → WebGPU (one place) — planned.
input_map.zig           platform → RmlUI input mapping — planned.
assets.zig              FileInterface over VFS; fonts; images — planned.
context.zig             EditorContext + GameContext lifetime — planned.
```

## Two contexts, one toolkit

- **`EditorContext`** — full-screen editor; scene projected into a central
  `RenderTarget`. Used only by `ember-editor`.
- **`GameContext`** — inside the scene target; independent virtual resolution.

## Hard rules (see `docs/RMLUI-PLAN.md`)

- No system malloc inside the frame; persistent/frame arenas; assert in debug.
- No GPU object creation inside the frame; pools filled at load; prewarm.
- C-only shim; same clang + `link_libcpp`; `RMLUI_STATIC_LIB`; pinned commits.
- No `Rml::*` across the C ABI; `ember.ui` is typed, **native RmlLua is ON**
  and attached to the engine's existing `lua_State` (shared state).
- `FileInterface` will sit over the engine's VFS/`.pak` after the migration.
- `zig build test` + `zig build` stay green. **Currently not linked into the
  build** (Fase 0 skeleton); ImGui is removed only after parity (Phase 5).

# libs/ — Native dependencies

Nothing in this folder is committed (see `.gitignore`): everything is obtained with:

```bash
bash libs/bootstrap.sh
```

The bootstrap is **idempotent**: it can be re-run without re-downloading.

## What it downloads

| Dependency | Pin (source of truth) | Destination | Use |
|---|---|---|---|
| cmake | latest official binary | `.tools/cmake/` | Dawn build |
| ninja | latest official binary | `.tools/ninja` | Dawn build |
| jinja2 | latest (venv) | `.tools/venv/` | Dawn's generator |
| GLFW | 3.4 tag | `libs/glfw/` | window + input (`platform.zig`) |
| Dawn | `libs/dawn.commit` | `libs/dawn/` + `install/` | WebGPU backend |
| Box2D | `libs/box2d.commit` | `libs/box2d/` | 2D physics |
| Dear ImGui | `libs/imgui.tag` | `libs/imgui/` | editor UI (cimgui binding) |
| Fonts | `libs/fonts.commit` | `libs/fonts/` | UI / text rendering |
| miniaudio | `libs/miniaudio.commit` | `libs/miniaudio.h` | audio backend |
| stb_image | vendored header | `libs/stb_image.h` | image decode |
| stb_truetype | vendored header | `libs/stb_truetype.h` | font rasterisation |

Each `*.commit` / `*.tag` file is the **single source of truth** for its
dependency; `bootstrap.sh` both reads and writes it. The Dawn pin is also
recorded in `DEPENDENCIES.md`. To refresh a dependency, change its pin file and
re-run `bootstrap.sh`; never hand-edit a vendored tree.

## Folder roles (reuse rules)

- **Vendored sources** (`glfw/`, `dawn/`, `box2d/`, `imgui/`, `fonts/`, and the
  single headers) are read-only from the engine's point of view. Fixes go
  upstream or into a small patch applied by `bootstrap.sh`, never inline.
- **Pins** (`*.commit`, `*.tag`) are metadata owned by `bootstrap.sh`.
- **Shared engine code** lives in `src/engine/*`, re-exported through
  `src/engine/root.zig`. There is deliberately **no `libs/shared/`**: a helper
  that imports a vendored lib is not dependency-free and cannot be reused by a
  headless test. Put reusable logic in `core/`, `platform/` or `ui/` instead.

## Boundaries

- The engine touches Dawn **only** through `src/engine/render/` (our wrapper).
  `webgpu.h` is never included outside that module.
- Pointer visibility is owned by exactly one place: `Window.showCursor()` in
  `src/engine/platform/platform.zig`. Do not add a second cursor system in the UI
  layer — a competing owner is what makes the pointer disappear after focus changes.
- Window sizing is a `WindowDesc` decision. `maximized` is opt-in; the editor uses
  it so the docks fill the monitor, while runtime and `ui_demo` keep their defaults.

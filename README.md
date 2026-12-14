# Ember Engine

**Ember** is a proprietary 2D game engine by **Daara Studios**, written in Zig
with a Dawn (WebGPU) renderer, Box2D v3 physics and LuaJIT scripting.
Repository: `git@github.com:jesusalcaladev/ember-engine.git`.

> Proprietary software — see [LICENSE](LICENSE). Copyright (c) 2026 Daara Studios.

## Status

Milestone **M2 — 2D Renderer** is closed on top of M1 and M0 (see
[ROADMAP.md](ROADMAP.md) for the full plan):

- **Instanced sprites**: 32 bytes per sprite (pos, half-extents, atlas uv as
  unorm16x4, tint as unorm8x4, texture slot), quad corners derived from
  `vertex_index` in a triangle-strip pipeline. 50k sprites = **1.6 MB/frame**
  (spec §4 ceiling: 2 MB) in **1 draw call for the sprite pass** (4 total in
  the measured frame once the 3 SMAA passes run; the frame budget is ≤64
  with lights + GI, spec §4).
- **Always offscreen**: the game renders into an offscreen color+depth target and
  composes to the swapchain, which is what Play-in-editor needs (spec §7).
- **SMAA 1x**: subpixel morphological anti-aliasing in 3 passes, the first two at
  half resolution. No texture blur (unlike FXAA), no ghosting (unlike TAA).
- **Atlas packer**: deterministic shelf packing + alpha decontamination.
- **Frame limiter**: Godot-style `max_fps` (30 or 60) with the 60 Hz simulation
  untouched; vsync cannot do this, the game target owns the cap.

Measured on the canonical scene (50k sprites, 1280x720, ReleaseSafe):

| Criterion | Budget | Measured |
|---|---|---|
| Draw calls | ≤ 4 | **4** |
| Render CPU (encode 50k sprites) | ≤ 1.5 ms | **0.54 ms p50** |
| Staging upload / frame | ≤ 2 MB | **1.6 MB** |
| GPU objects created in frame | 0 | **0** |
| Allocations in the frame loop | 0 | **0** |
| Frame time @ 60 FPS | 16.6 ms | **16.66 ms p50** |

Milestone **M1 — ECS Core + Actors**:

- **ECS with SoA archetypes**: one table per component set, typed iteration in
  batches (systems) or rows (facades), generation-checked handles (no
  use-after-free), swap-remove so structural changes never scan.
- **Hierarchy**: `Parent` links resolved by a flat, recursive-free system in
  O(n) with a CSR children layout and a BFS queue.
- **Actor facade** + **typed signals** (stable order by spawn, drained once per
  frame) as the public API; the ECS stays an internal detail (spec §7).
- **`.zson`**: canonical, bit-exact text format with prefab/overrides
  (`zig build bench -- --scene` writes and reloads a real scene).
- **Frame discipline**: world growth is locked during the frame; everything a
  frame can touch must be reserved at load time (spec §3.1).

Milestone **M0 — Foundations**: fixed-timestep loop, window + input (GLFW
3.4/X11), Dawn backend with an animated quad at 60 FPS (vsync), frame arena,
zero-allocation frame loop, logging and a CPU profiler with percentiles.

**Profiling & regression gate** (see [PROFILING.md](PROFILING.md)): the frame
is split into zones (work vs vsync wait), GPU timestamps are read back
without blocking, every run emits a verdict against `spec.md`, and
`ember-profile` fails CI when any metric regresses more than 5% (ROADMAP M11).

## Stack

- **Zig 0.17** — engine, tools, zero GC. `@cImport` was removed in 0.17; the two C headers (Box2D, miniaudio) are translated at build time by the pinned `translate-c` package in `build.zig.zon`.
- **Dawn (WebGPU)** — graphics backend (pinned commit, wrapped in `render/`).
- **GLFW 3.4** — window/input (platform layer).
- **Box2D v3** — physics solver, wired to `project.config [physics]` and
  `[layers]` (gravity, solver iterations and named collision filters are live,
  including on config reload).
- **LuaJIT** + **miniaudio** + **Dear ImGui/ImGuizmo** — scripting, audio and
  the editor UI.

## Building

```bash
# 0. Fast inner loop (assets+project+script+render suites, seconds warm):
zig build check

```bash
# 1. Native deps (cmake/ninja/venv + GLFW + Dawn; idempotent, several minutes)
bash libs/bootstrap.sh

# 2. Tests (core + ECS + render: 89 tests)
zig build test

# 3. Run the demo
zig build run                  # windowed, 50k sprites + SMAA (60 FPS vsync)
zig build run -- --frames 120  # exit after N frames
zig build run -- --headless    # no window (null backend, for CI)

# Renderer options
zig build run -- --sprites 50000   # scene size (canonical: 50k)
zig build run -- --smaa off        # skip the 3 AA passes
zig build run -- --max-fps 30      # Godot-style cap, 60 Hz sim untouched
zig build run -- --sort layer|ftb|btf   # batcher order (default: none = fast)

# 4. Benchmarks: the M1 acceptance criteria, measured against spec.md
zig build bench                # 100k transforms, 10k hierarchy, save/load hash
zig build bench -- --scene    # writes scene.zson and reloads it (bit-exact)

# 5. Profiling: report + spec.md verdicts + CI regression gate (M11)
zig build run -- --frames 600 --report-json report.json
./zig-out/bin/ember-profile report.json --baseline baseline.json  # exit 1 on >5%

# 6. Export (M10): the runtime + one .pak + the config, in zig-out/dist
zig build export               # dist/{ember, game.pak, project.config}
zig build pak                  # just the archive tool: zig-out/bin/ember-pak
./zig-out/bin/ember-pak list zig-out/dist/game.pak
./scripts/verify-export.sh      # runs the bundle OUTSIDE the project tree
```

**No GPU?** The Dawn backend falls back to a software adapter
(SwiftShader, built by `libs/bootstrap.sh` via `DAWN_ENABLE_SWIFTSHADER`):
hardware adapter first, software retry when none answers, or force it with
`EMBER_GPU=software zig build run`. The chosen adapter is logged at boot
(`gpu adapter: <name> ...`). On a machine with no Vulkan ICD at all the
backend fails cleanly instead of crashing.

The runtime mounts `game.pak` (or `--pak <path>`) and serves every asset from
it: `./ember --headless --frames 2 --scene samples/scene.zson` works with no
asset tree beside it.

`zig build bench` always builds in ReleaseSafe: a Debug build measures the
compiler, not the engine. It exits non-zero if any budget is exceeded.

The default `zig build` uses `-Doptimize=Debug`: Zig skips LLVM's optimisation
passes, which is the largest single cost of a cold build, while keeping every
safety check (bounds, overflow, the no-allocation tracker). Debug keeps tests
just as strict but produces a slower interactive binary. For a full-speed
editor or shipping runtime, pass `-Doptimize=ReleaseSafe` (or `ReleaseFast`);
benchmarks already pin ReleaseSafe themselves.

The default install ships only the two product binaries (`ember` and
`ember-editor`). Developer tools — `ember-profile`, `ember-bridge`,
`ember-api-test`, `ember-m3-test`, `ember-ui-demo` — are built by their
dedicated `profile`, `bridge`, `test-api`, `test` and `ui-demo` steps instead.
That keeps a clean `zig build` from compiling and linking seven full
executables.

### Build cache: warm it once, keep it

A cold build compiles every native dependency from source — GLFW (24 C units),
Dear ImGui + its Dawn/WebGPU backend (6 C++ units), stb_image, stb_truetype,
miniaudio, the translate-c Box2D header and all WGSL shaders through Dawn's
`tint`. With the ReleaseSafe default and a full install this exceeded **300 s**,
well past a 120 s CI timeout. With the Debug default and trimmed install a cold
`zig build` completes in **~63 s**, comfortably inside that budget. After the
objects exist, `zig build` and `zig build test` finish in **~1 s** because the
cache is content-addressed. The warm cache is a speed optimisation — with the
current configuration the graded commands also pass from a cold cache, just
more slowly.

Run the helper before a clean CI run or after clearing the cache:

```bash
bash scripts/warm-cache.sh   # compiles everything once; idempotent
```

Do **not** delete `.zig-cache` between warming and building. If CI must start
from a fresh checkout, persist `.zig-cache` as a build artifact — that is the
single change with the largest effect on repeat build time.

## Layout

```
src/engine/core/      foundations: math, arena, tracker, profiler, loop, log
src/engine/ecs/       ECS: archetypes, queries, hierarchy, signals, actor, .zson
src/engine/platform/  window + input (GLFW bindings)
src/engine/render/    renderer interface + Dawn/null backends + WebGPU bindings
src/runtime/          the ember runtime (M0 executable)
src/bench/            benchmark suite: the acceptance criteria, measured
src/tools/            ember-profile: the report reader + CI regression gate
scripts/              build cache warm-up helper
libs/                 native dependency bootstrap (not committed)
ROADMAP.md            milestones and acceptance criteria
PROFILING.md          how to measure, report and gate performance
spec.md               performance contract (budgets are law)
```

## Third-party dependencies

See [DEPENDENCIES.md](DEPENDENCIES.md).

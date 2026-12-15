# Ember Engine Documentation

**Ember** is a 2D game engine written in [Zig](https://ziglang.org/) with a
[WebGPU](https://www.w3.org/TR/webgpu/) renderer (via Dawn), an ECS core, and
[LuaJIT](https://luajit.org/) scripting. It is developed by Daara Studios.

---

## Start Here: Your Learning Path

New to Ember? Follow this path. Each step builds on the previous one.

> **Editor Note:** The Ember Editor automates scene and script creation. In a
> real workflow, you build scenes visually and attach behaviors from a
> palette -- the editor generates `.zson` and `.lua` files for you. The guides
> below teach the underlying concepts so you understand what the editor
> produces and can debug, customize, and extend your games.

### Level 0 — I have never made a game

1. [Installation](getting-started/installation.md) — Build and run the engine (10 min)
2. [Quickstart](getting-started/quickstart.md) — Something moving on screen in 5 minutes
3. [Learning Lua: Fundamentals](guides/learning-lua.md) — Lua from zero (sections 1–5)

### Level 1 — I know Lua but never used Ember

1. [Quickstart](getting-started/quickstart.md) — Get something running fast
2. [Understanding Scenes](getting-started/first-scene.md) — The `.zson` format
3. [Understanding Behaviors](getting-started/first-script.md) — Behaviors and the `self` table
4. [Lua in Ember](guides/ember-lua.md) — The engine API in depth
5. [First Game](guides/first-game.md) — Build a complete mini-game

### Level 2 — I want to understand the engine

1. [Architecture Overview](architecture/overview.md) — How the layers connect
2. [Memory Model](architecture/memory.md) — Frame arena, zero-allocation loop
3. [Determinism](architecture/determinism.md) — Fixed timestep, PRNG, serialization
4. [Profiling](architecture/profiling.md) — spec.md, CI gate, budgets

### Level 2.5 — I want to know how a subsystem is built

- [Code Editor core](internals/code-editor.md) — Buffer, cursor, highlighter, find
- [Editor recovery & prefabs](reference/editor-recovery-prefabs.md) — Autosave, hot reload, flat prefabs
- [Editor viewport](reference/editor-viewport.md) — The region, the camera, the gizmo, the HUD
- [Asset pipeline](reference/asset-pipeline.md) — Import, `.pak`, VFS, hot reload
- [Benchmarks](internals/benchmarks.md) — What is measured and what it costs
- [Build system](internals/build-system.md) — Modules, steps, tests
- [Entity streaming](internals/streaming.md) — Cells, residency, budgets, dormancy, `stream.*`

### Level 3 — I want the full API reference

- [Lua API Reference](reference/script-lua-api.md) — Every binding, with examples
- [Component Index](reference/components/README.md) — Every component, one page each: what it is, what drives it, how they connect
- [Tweens and Timers](reference/tween-and-timer.md) — The sequencing toolkit: the clock, the timer, the tween
- [First Game](guides/first-game.md) — A real project: a scene, a behavior, a flow, a coroutine
- [Core Math](reference/core-math.md) — Vec2, Mat4, Rect2, scalar functions
- [Core Loop](reference/core-loop.md) — The fixed step, the game clock, the global time scale
- [Random](reference/core-random.md) — Deterministic PRNG
- [Noise](reference/core-noise.md) — Procedural noise
- [ECS](reference/ecs-entities.md) — Entities, components, actors, queries
- [Animation clips](reference/ecs-animation.md) — The `.anim` format, GUID identity, root motion, the method track
- [Rendering](reference/render-pipeline.md) — Pipeline, batching, atlas
- [Game UI](reference/game-ui.md) — Text, HUD, menus: `Label`/`UiButton`/`UiPanel`/`UiProgressBar`, anchors, `ui.*`, `ui_pressed` and `scene.tint`
- [Scripting](reference/script-behaviors.md) — Behaviors, state machines, hot-reload
- [Global scripts](reference/global-scripts.md) — Lua sin actor: managers, game flow, score; `globals.get` y la sección `scripts` de `project.config`
- [Physics](reference/physics-overview.md) — Port, bodies, shapes, the sync contract
- [Audio: the mixer](reference/audio-system.md) — The two threads, the port, voices, the bank, latency
- [Audio: buses](reference/audio-buses.md) — Sixteen named gains, solo, sends, the mixer-panel API
- [Audio: emitters](reference/audio-emitters.md) — `SoundEmitter2D` and the `sound.*` surface
- [Audio: config](reference/audio-config.md) — The `audio` section of `project.config`

### Level 4 — I want to build real games

- [Common Patterns](guides/common-patterns.md) — Movement, camera, collision, spawning, pause and slow motion
- [First Game](guides/first-game.md) — A complete collector game tutorial
- [State Machines](reference/script-state-machines.md) — Declarative state management
- [Tweens and Timers](reference/tween-and-timer.md) — Sequencing without a frame counter
- [Component Index](reference/components/README.md) — Which component do I need?
- [Steering Behaviors](reference/script-lua-api.md#steer) — AI movement
- [Collision Layers](reference/ecs-collision-layers.md) — What hits what, by name
- [Open World Physics](reference/physics-open-world.md) — 200k bodies at 60 Hz

---

## Reference index

| Topic | Document |
|---|---|
| Lua bindings (every function) | [script-lua-api](reference/script-lua-api.md) |
| Physics: port, bodies, sync | [physics-overview](reference/physics-overview.md) |
| Physics: activity tiers, open world | [physics-open-world](reference/physics-open-world.md) |
| Collision layers & tuning | [ecs-collision-layers](reference/ecs-collision-layers.md) |
| Components (the registry) | [ecs-components](reference/ecs-components.md) |
| Components (one page each, and how they connect) | [components/](reference/components/README.md) |
| The clock, the timer, the tween | [tween-and-timer](reference/tween-and-timer.md) |
| A whole project, end to end | [first-game](guides/first-game.md) + [samples/first-game](../samples/first-game/) |
| Entities, actors, queries, signals, hierarchy, serialization | [ecs-entities](reference/ecs-entities.md) and siblings |
| Animation clips, tracks, root motion | [ecs-animation](reference/ecs-animation.md) |
| Math, random, noise, time | `core-*` |
| Rendering | `render-*` |
| Asset pipeline: import, `.pak`, VFS, hot reload | [asset-pipeline](reference/asset-pipeline.md) |
| Audio: mixer, threads, voices, bank | [audio-system](reference/audio-system.md) |
| Audio: buses, solo, sends | [audio-buses](reference/audio-buses.md) |
| Audio: emitters, `sound.*`, hot-reload | [audio-emitters](reference/audio-emitters.md) |
| Audio: the `audio` config section | [audio-config](reference/audio-config.md) |

---

## Quick Navigation

| I want to... | Go to |
|---|---|
| Build the engine | [Installation](getting-started/installation.md) |
| See something move | [Quickstart](getting-started/quickstart.md) |
| Learn Lua from zero | [Learning Lua](guides/learning-lua.md) |
| Learn the Ember API | [Lua in Ember](guides/ember-lua.md) |
| Understand scenes | [Understanding Scenes](getting-started/first-scene.md) |
| Understand behaviors | [Understanding Behaviors](getting-started/first-script.md) |
| Make a game | [First Game](guides/first-game.md) |
| Copy-paste patterns | [Common Patterns](guides/common-patterns.md) |
| Understand the engine | [Architecture](architecture/overview.md) |
| Look up a function | [Lua API Reference](reference/script-lua-api.md) |
| Play or mix a sound | [Audio: emitters](reference/audio-emitters.md) and [buses](reference/audio-buses.md) |
| Debug a problem | [Troubleshooting](getting-started/troubleshooting.md) |

---

## What is Ember?

Ember is a **2D game engine** with these core ideas:

- **Scenes are text.** The editor generates `.zson` files as you build
  visually — a canonical, diffable, bit-exact format.
- **Behavior is Lua.** Gameplay logic runs in LuaJIT scripts bound to actors.
  Hot-reload works: edit the file, see the change, keep your state.
- **The ECS is hidden.** You work with actors and components. The data-oriented
  ECS underneath is an implementation detail.
- **Zero allocations in the frame loop.** The engine never allocates during
  gameplay. Capacities are reserved at load.
- **Deterministic.** Fixed 60 Hz timestep, seeded PRNG, stable signal order.
  The same inputs always produce the same outputs.

### The Lua API at a Glance

Ember exposes a small set of global tables to Lua scripts:

| Table | Purpose |
|---|---|
| `actor` | Transform, spatial queries, signals (methods on `self`) |
| `vec2` | 2D vector math (zero-allocation scalar form + table form) |
| `math` | Scalar math: clamp, lerp, smoothstep, move_toward, etc. |
| `input` | Action-based input: `is_action_pressed`, `is_action_down`, `get_axis` |
| `log` | Engine log sink: `log.info`, `log.warn` |
| `rand` | Deterministic RNG: seed, float, int, chance, gauss, shuffle |
| `noise` | Procedural noise: value, perlin, simplex, fbm, ridged |
| `sm` | Declarative state machines: add_state, add_transition, fire, state |
| `physics` | Rigid-body queries: cast_ray, line_of_sight, stats, set_view, set_focus |
| `audio` | The mixer: play_file, play_stream, buses, solo/sends, stats |
| `sound` | This actor's `SoundEmitter2D`: play, stop, volume/pitch, radius, is_playing, describe |
| `world` | Spatial queries: `world.nearby` |
| `steer` | Steering behaviors: seek, flee, arrive, pursue, evade, wander, avoid, flock |

### Project Structure

```
src/engine/core/       Foundations: math, arena, profiler, logging, RNG, noise
src/engine/ecs/        ECS: archetypes, queries, hierarchy, signals, actors, .zson
src/engine/platform/   Window + input (GLFW 3.4 / X11)
src/engine/render/     Renderer interface + Dawn backend + WebGPU bindings
src/engine/script/     LuaJIT scripting: VM, sandbox, bindings, behaviors, steering
src/engine/editor/     In-engine code editor core: buffer, cursor, highlighter, find
src/runtime/           The ember executable (the game loop)
src/bench/             Benchmark suites (acceptance criteria, measured)
src/tools/             ember-profile: report reader + CI regression gate
```

---

## License

Proprietary software. Copyright (c) 2026 Daara Studios. See
[LICENSE](https://github.com/jesusalcaladev/ember-engine/blob/main/LICENSE).

# Entity streaming and off-camera dormancy

The streaming manager decides **which entities exist in the world right now** and
**which ones keep ticking off-camera**. It lives in
`src/engine/streaming/root.zig`; the runtime owns one instance per scene and the
`Streamable` component (`src/engine/ecs/components/streamable.zig`) is how a
scene opts an entity in.

## Three axes, never one flag

| Axis | Values | Decided by |
|---|---|---|
| Existence | resident / dormant / streamed out | the streaming manager |
| Simulation | full / coarse proxy / kinematic / frozen | physics activity tiers |
| Render | visible / LOD / not drawn | frustum culling + texture residency |

An entity just off-screen is worth simulating and not worth drawing. An entity
far away is worth neither. An entity that was streamed out does not exist in the
ECS at all until it returns. Collapsing those into one `visible` flag is how an
engine ends up deleting something that still mattered, or paying for something
nobody can see.

## Two classes of entity

`Streamable.class` chooses the semantics:

- **`streamed`** (the default): outside the unload radius the entity is
  snapshotted to a ZSON prefab document, despawned, and re-instantiated when it
  returns. It keeps **no runtime state** across the gap.
- **`persistent`**: never despawned. Outside the dormant radius it is dormant:
  its sprite is hidden, it is ticked at a low fixed cadence with a budget, and an
  optional script hook runs at that cadence.

The runtime enforces two rules when it registers entities, so streaming cannot
silently eat state:

1. an entity with a `Script` is persistent — a Lua instance's table cannot be
   restored from a component snapshot;
2. an entity with a `RigidBody2D` is persistent — re-instantiation would create a
   solver body the sector grid has never filed.

Everything else may stream: it is stateless by construction.

## How residency is decided

- Entities are filed in a hash of **cells** (`cell_size`, 512 world units by
  default) the moment they are registered.
- When the camera crosses a cell boundary, the manager acquires cells within
  `load_radius` and releases cells beyond `unload_radius`. The band between the
  two is **hysteresis**: without it a cell sitting on the boundary would load
  and unload every frame.
- Loading and unloading are **deferred queues** applied at the end of the
  update, capped by `max_loads_per_frame` / `max_unloads_per_frame`. A budget of
  32 means a hitch of 32 entity activations, never an unbounded one.
- A persistent entity between `dormant_radius` and the unload radius goes
  dormant. The dormant slice ticks at most `dormant_budget` entities per frame,
  round-robin, each at its own `dormant_hz` (default 4 Hz).
- The dormant tick is **cheap on purpose**: no solver, no broadphase, no Lua per
  entity by default. It integrates a bodyless entity's Transform by its
  Velocity and calls the optional hook. Entities with a `RigidBody2D` are
  skipped: their movement is the physics tiers' job.
- Pinned entities (`stream.pin`, `Streamable.pinned`) are never unloaded and
  never dormant.

## Why it stays cheap

| Work | Cost per frame |
|---|---|
| Cell check | only when the camera crosses a cell; O(cells in radius) |
| Load / unload | budgeted, constant |
| Dormant tick | fixed slice, constant |
| Render | only resident entities reach the batcher |
| Reintegration | budgeted with the loads |

Nothing here walks the world per frame. The one O(entities-in-view) pass runs
only on a cell crossing, which is a few times per second at walking speed, and
it is the same amortised shape the physics retune already uses.

## Lua API

```lua
stream.set_enabled(true)
stream.set_mode("cells")          -- "off" | "cells" | "whole_map"
stream.set_radius(1536, 2048)      -- load, unload (unload must exceed load)
stream.pin(self, true)             -- never unload / never dormant
stream.is_resident(self)          -- false once streamed out
local s = stream.stats()           -- resident, dormant, streamed_out, cells, loads, unloads, dormant_ticks
```

The bindings cross into the runtime through `script.context.StreamHooks`, a
vtable, because the `script` module cannot import the engine's streaming module.
A harness with no manager answers zeros and refuses changes.

## project.config

```text
streaming {
  enabled true
  mode "cells"
  cell_size 512
  load_radius 1536
  unload_radius 2048
  dormant_radius 1024
  dormant_hz 4
  max_loads_per_frame 32
  max_unloads_per_frame 32
  dormant_budget 64
}
```

## Editor

The Details inspector draws a **Streaming** section for entities carrying the
`Streamable` component: class (Streamed/Persistent), pinned, and dormant Hz.
Scene authors therefore mark entities and tune them without touching Lua.

## Physics view culling

Separate feature, and **off by default**. `physics.set_view(...)` from Lua (or a
project setting, when one is wired to a camera) lets the physics activity system
skip bodies outside the camera rectangle. It is not enabled by streaming, and
streaming is not enabled by it: one is about entity existence, the other about
how much solver a body gets.

## Known limits

- A streamed entity is self-contained: cross-entity references to entities
  outside its snapshot fall back to scene-id resolution, and a `Parent` pointing
  outside the subset is dropped. Keep hierarchies persistent or in one cell.
- Script state is not restored for streamed entities; that is why scripted
  entities are persistent.
- Dormant scripts need the runtime's hook to be throttled; the manager only
  provides the cadence and the budget.

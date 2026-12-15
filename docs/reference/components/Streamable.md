# Streamable — component id 24

**Registry name:** `Streamable` · **id:** 24

**What it is:** the per-entity streaming policy. An entity carrying it opts into
the streaming manager: cell-based residency around the camera, off-camera
dormancy, or both. Without it the entity is never touched by streaming.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `class` | `StreamClass` | `.streamed` | `streamed` (0) may despawn and re-instantiate; `persistent` (1) never despawns |
| `pinned` | `bool` | `false` | Never stream out, never go dormant (player, quest target, held object) |
| `dormant_hz` | `f32` | `0` | Off-camera tick rate for this entity; `0` = the project default |

**Driven by:** `src/engine/streaming/root.zig` (`Manager`), fed by the runtime's
frame loop. Cells are 512 world units by default; `load_radius` 1536,
`unload_radius` 2048, `dormant_radius` 1024.

**Lua:** `stream.set_enabled`, `stream.set_mode`, `stream.set_radius`,
`stream.pin(self, pinned)`, `stream.is_resident(self)`, `stream.stats()`.

**Connects to:** `Transform` (the cell is its position at registration), the
renderer (a dormant sprite is hidden), the physics activity tiers (separate: a
streamed entity's body is persistent by the runtime's rule) and the ZSON prefab
path (`encodeToStringEntities` / `instantiateInto` snapshot a streamed entity).

**Gotchas:**
- The RUNTIME overrides the class to `persistent` for entities with a `Script` or
  a `RigidBody2D`: a Lua instance's table and a solver body cannot be restored by
  re-instantiation. Everything else may stream.
- A streamed entity must be self-contained. A `Parent` pointing outside its
  snapshot is dropped, and cross-entity references resolve by scene id.
- Residency is runtime state, not a field: it lives in the manager, so saving a
  scene never records where the player was standing.
- The dormant tick skips entities with a `RigidBody2D`: the solver owns their
  transform.

---

← [Component index](README.md) · [Registry mechanics](../ecs-components.md) · [Lua API](../script-lua-api.md)

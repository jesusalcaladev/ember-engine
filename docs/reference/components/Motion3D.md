# Motion3D

**Source:** `src/engine/ecs/components/motion3d.zig` · registry id **32** · `.zson` name `Motion3D` · see [3D gameplay](../internals/math3d.md).

Plain-data sphere body for the 3D gameplay slice. `physics.System3D` integrates `velocity` with gravity each fixed tick, resolves it against AABB obstacles and writes `grounded`.

| Field | Type | Default | Description |
|---|---|---|---|
| `velocity` | `Vec3` | `(0, 0, 0)` | Linear velocity in world units/s. |
| `radius` | `f32` | `1` | Collision sphere radius; must be finite and positive. |
| `grounded` | `bool` | `false` | Set by the system when the last contact normal points up. |

Lua: `actor.set_velocity3d(self, x, y, z)` / `actor.get_velocity3d(self)`. `actor.spawn3d` attaches this component automatically, so a Lua-spawned actor is immediately simulated.

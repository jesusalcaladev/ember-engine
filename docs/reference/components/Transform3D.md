# Transform3D

**Source:** `src/engine/ecs/components/transform3d.zig` · registry id **29** · `.zson` name `Transform3D` · see [math3d](../../internals/math3d.md).

A 3D-ready local transform: plain data with the same previous-tick snapshot contract as `Transform`, so a future 3D renderer can interpolate without touching simulation state.

| Field | Type | Default | Description |
|---|---|---|---|
| `position` | `Vec3` | `(0, 0, 0)` | Local position. |
| `rotation` | `Quat` | identity | Local rotation (four f32s). |
| `scale` | `Vec3` | `(1, 1, 1)` | Local scale. |
| `prev_position` | `Vec3` | `(0, 0, 0)` | Previous tick's position. |
| `prev_rotation` | `Quat` | identity | Previous tick's rotation. |
| `prev_scale` | `Vec3` | `(1, 1, 1)` | Previous tick's scale. |

`capturePrevious()` snapshots the live fields; `interpolated(alpha)` lerps position/scale and **slerps** rotation; `toMat4()` produces a column-major TRS matrix. `World.spawn`, `World.add` and the `.zson` decoder all seed `prev_*` from the live value, so a freshly saved/loaded or added transform does not slide in from the origin.

Lua: `actor.get_position3d(self)`, `actor.set_position3d(self, x, y, z)`.

The 2D renderer does not draw this component; `ecs.transform3d_system.Resolver` consumes it and the runtime's `camera3d` scene marker selects a camera driven by it.

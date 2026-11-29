# Light3D

**Source:** `src/engine/ecs/components/light3d.zig` · registry id **31** · `.zson` name `Light3D` · see [math3d](../../internals/math3d.md).

Plain-data directional light for the 3D scene path. The first enabled row in the world feeds the runtime's instanced-mesh tint through `render.lighting3d` (ambient + lambert); the 2D lighting pipeline is untouched.

| Field | Type | Default | Description |
|---|---|---|---|
| `direction` | `Vec3` | `(0, -1, 0)` | Direction the light RAYS travel; a surface facing `-direction` is lit. |
| `color` | `Vec3` | `(1, 1, 1)` | Linear RGB, normally 0..1. |
| `intensity` | `f32` | `1` | Multiplier for the lambert term. |
| `enabled` | `bool` | `true` | Disabled rows are skipped. |

Shading is finite-value disciplined: non-finite normals/directions give zero light instead of a NaN tint that would blank a whole draw run. Source: `src/engine/render/lighting3d.zig`.

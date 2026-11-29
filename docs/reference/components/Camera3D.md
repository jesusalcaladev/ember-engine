# Camera3D

**Source:** `src/engine/ecs/components/camera3d.zig` · registry id **30** · `.zson` name `Camera3D` · see [math3d](../../internals/math3d.md).

3D-ready camera configuration as plain data: perspective or orthographic, with the WebGPU depth convention `[0, 1]` used by `core.math3d`.

| Field | Type | Default | Description |
|---|---|---|---|
| `position` | `Vec3` | `(0, 0, 8)` | World-space eye (authoritative only for a root camera). |
| `rotation` | `Quat` | identity | Camera orientation; looks down local -Z. |
| `projection` | enum | `perspective` | `perspective` or `orthographic`. |
| `fov_y` | `f32` | 45° | Vertical field of view, radians. |
| `aspect` | `f32` | 16/9 | Viewport width / height. |
| `near`, `far` | `f32` | 0.1 / 1000 | Clip planes. |
| `ortho_half_height` | `f32` | 5 | Half-height in world units (ortho only). |
| `enabled` | `bool` | `true` | First enabled camera in slot order wins. |

Methods: `setPerspective`, `setOrthographic`, `lookAt`, `viewMatrix`, `projectionMatrix`, `viewProjection`, `project`, `screenRay`, `frustum`. A parented camera's view must come from `transform3d_system.Resolver.viewProjection(camera, node)` — the resolved parent's world matrix wins over the local fields.

Lua: `actor.get_camera3d(self)`, `actor.set_camera3d(self, fov_y, aspect, near, far)`.

A scene opts the runtime into this camera by declaring an entity named `camera3d` carrying this component; no marker means the ordinary 2D camera still draws.

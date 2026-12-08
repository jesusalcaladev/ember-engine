# Future 3D connections (`core.math3d`)

**Source:** `src/engine/core/math3d.zig`, exported as `core.math3d` from
`src/engine/core/root.zig`.

Ember ships 2D. This module is the **only** 3D trace deliberately kept: pure,
allocation-free math that a future milestone can build on without having to
reinvent vectors, rotations or projections. Nothing in gameplay, rendering,
scripting, serialization or the runtime imports it — the 3D door is open, but
there is no 3D scene layer in the engine.

## What is here

- `Vec3`, `Quat`, `Aabb3`, `Ray3`, `Plane`;
- full 3D column-major `Mat4` operations: TRS, `lookAt`, `perspective`, `ortho`,
  `invert`, `transpose`, `transformPoint/Direction`, `projectToNdc`,
  `rayFromNdc`, `frustumPlanes`;
- WebGPU depth convention `[0, 1]`, finite fallbacks instead of NaN.

## What is deliberately NOT here

No registered 3D components, no 3D Lua API, no culling system, no 3D physics
or lighting, no mesh pipeline, no runtime camera path. Those were removed so
the engine stays a focused 2D engine; this module is the future connection.

All functions are unit-tested and run with `zig build test`.

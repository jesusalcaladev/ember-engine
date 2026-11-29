# The 3D-ready core (`core.math3d`)

**Source:** `src/engine/core/math3d.zig`, exposed as `core.math3d` in
`src/engine/core/root.zig`. The registered 3D components are
`src/engine/ecs/components/camera3d.zig`, reachable as
`ecs.components.Camera3D`. The Lua surface lives in
`src/engine/script/bindings.zig` and `src/engine/script/metadata.zig`.

Ember ships 2D. This layer exists so that shipping 2D does not **close the door
to 3D**: a future milestone does not have to reinvent vectors, rotations,
projection, picking or culling. It is pure math — no native dependency, no
allocation, no renderer change, no `.zson` change.

## What is in it

| Type / function | Purpose |
|---|---|
| `Vec3` | `x, y, z` with add/sub/scale/cross/dot/len/normalize/lerp/damp/project/reject/reflect/moveToward |
| `Quat` | axis-angle, Euler, look-rotation, basis↔matrix, Hamilton product, `rotate(Vec3)`, shortest-arc `slerp` |
| `Aabb3` | min/max box: center, extents, closest point, unions, ray test, conservative frustum test |
| `Ray3`, `Plane` | slab ray/AABB intersection, ray/plane intersection, signed distances |
| `trs`, `lookAt` | translate·rotate·scale and a right-handed view matrix with degenerate-input fallbacks |
| `perspective`, `ortho` | WebGPU depth **[0, 1]** projections; rare infinity-far case included |
| `invert`, `transpose`, `multiply` | general 4×4 inverse with partial pivoting (`null` when singular) |
| `transformPoint`, `transformDirection` | affine/Direction transforms on the existing column-major `Mat4` |
| `projectToNdc`, `rayFromNdc` | world→screen and screen→world picking |
| `frustumPlanes` | six normalized Gribb–Hartmann planes, ZO near plane |

All operations are total on their documented domain: a zero-length vector
maps to zero, a degenerate camera falls back to world axes, an invalid frustum
returns identity, and a singular matrix returns `null`. A NaN from a helper
would silently poison every downstream multiply, so these are tests, not
comments.

## Conventions (why they are pinned)

- **Right-handed**, camera looks down `-Z`; `Vec3.forward` is `(0, 0, -1)`.
- **Column-major** matrices `m[col * 4 + row]` — the same layout `math.Mat4`
  already uses and WGSL's `mat4x4<f32>` expects. A future shader can consume
  these uniforms directly.
- **Depth 0..1** (WebGPU), not OpenGL's -1..1. `perspective(..., far = inf)` is
  handled explicitly.
- `Plane` is `dot(normal, p) + d >= 0` on the inside, normalized so
  `signedDistance` is a world-space distance.

`math.zig`'s 2D contract (`Vec2`, `Rect2`, `orthoPixels`, `rotateZ`, ...) is
untouched. `math3d.zig` adds a third axis beside it instead of rewriting it.

## Engine-boundary integration

`src/engine/root.zig` re-exports `math3d`, `Camera3D`, `Transform3D` and
`frustum`. `Transform3D` (`src/engine/ecs/components/transform3d.zig`) is a
registered component (registry id 29): plain data with previous-tick
snapshots, `slerp` interpolation and a `toMat4` for a future uniform buffer.
Both types were APPENDED to `component_list`, so no existing dense id moved.

`src/engine/ecs/frustum.zig` is the culling entry point: `Culler.init(vp)`
extracts the six planes once, then `containsAabb`, `containsSphere`,
`cullAabbs` and `cullSpheres` answer visibility in batches with zero
allocation. It has no camera dependency, so the 2D sprite bounds can use the
same operation a 3D mesh culler will use later. A false positive draws an
off-screen object; a false negative drops an on-screen one, so the support
point test only rejects when every corner is outside a plane.

`ViewRect.culler()` turns the 2D view into an orthographic view-projection, and
`Renderer2D.collectWithCuller()` feeds a `Culler` into the **same** instance
loop as the rect fast path (`collectFiltered` just forwards to that loop with
the culler null). A test asserts the two paths draw and cull the identical set
of sprites. The flat-quad `Culler.containsFlatRect` avoids building an `Aabb3`
per sprite: on 50k sprites the measured p50 was 5.75 ms for the rect path and
6.57 ms (1.14x) for the plane path in Debug; `zig build test-light` gates the
ratio at 4x on every run so the 3D door cannot become a frame regression.

## The `Camera3D` component

`Camera3D` is plain data with defaults: position, rotation, projection mode,
fov/aspect/near/far or ortho half-height, and `enabled` — the same shape of API
as `Camera2D`. It offers `viewMatrix`, `projectionMatrix`, `viewProjection`,
`project`, `screenRay` and `frustum`.

It is **registered** as the last entry of `registry.component_list` (id 30),
appended after every pre-existing type: dense ids are the `.zson` encoding, so
an insertion would have renumbered committed scenes. Its system is
`ecs.transform3d_system` and the runtime's scene marker, documented below.

## Lua: `vec3.*`

The scripting layer exposes `vec3.new`, `length`, `normalized`, `dot`, `cross`,
`distance`, `direction` and `lerp`. As with `vec2`, `vec3.new` is the allocating
table form for state; the rest take and return numbers, so a per-frame call is
one C call and zero Lua allocations. Each binding has metadata (signature,
typed params/returns, summary, runnable example) and is in the generated
`meta/ember.lua` stub. `zig build test-api` drives all of them against a real
LuaJIT VM.

## Verification

`zig build test` runs the math3d, camera3d and loop suites with no GPU:
projection near/far mapping, quaternion↔matrix agreement, inverse identities,
frustum inside/outside, ray/AABB and ray/plane intersections, NDC ray
round-trips, camera projection/picking, and NaN/negative-delta clock guards.
`zig build stubs` regenerates the Lua API from metadata; CI fails on drift.

## Measured budget (`zig build bench`, ReleaseSafe)

`src/bench/main.zig` now measures both culling entry points over 240 frames of
50,000 boxes against a real perspective view-projection, with a sanity check
that rejects an empty cull:

| Path | p50 | Budget | p99 | Ceiling |
|---|---|---|---|---|
| `Culler.containsAabb` (general 3D box) | 0.757 ms | 1.5 ms | 1.344 ms | 10 ms |
| `Culler.containsFlatRect` (2D sprite quad) | 0.386 ms | 0.75 ms | 0.741 ms | 10 ms |
| 10k-node world transform resolve + parented camera VP + planes | 1.318 ms | 2.0 ms | 2.383 ms | 10 ms |

The budgets are ~1.5-2x the measured numbers, so a regression is a blocking
bench failure rather than a note in a log. Both 3D types are now registry
entries (ids 29 and 30) with canonical `.zson` names and four Actor bindings
(`get/set_position3d`, `get/set_camera3d`); a round-trip test pins the format. A scene-opted-in runtime also pays
only O(1) per frame for its marker check: `scene3d marker sync p50 0.012 ms`
over 1k checks in a 50k-actor level (`findByName` runs once at load).

## The headless 3D system

`src/engine/ecs/transform3d_system.zig` is the behaviour behind the registered
data: `Resolver` composes `Transform3D` locals into world matrices for a scene
tree whose parents may appear after their children, with all buffers reserved
in `init` (zero allocation per resolve). Cycles terminate: unresolved nodes
keep their local matrix and `resolve` returns the count it finished, so a tool
can report a broken hierarchy. `viewProjection(camera, node)` uses the
RESOLVED world matrix instead of the camera's local fields — moving a parent
moves what the camera sees — and feeds the same `frustum.Culler`. It is a real
headless runtime path, measured above, that still touches neither the 2D
renderer nor the registry.

## Render-side integration

`render.makeCamera3D(camera, world_matrix, width, height)`
(`src/engine/render/render.zig`) turns a parented `Camera3D` into the SAME
`render.Camera` the runtime hands to `Renderer.beginScene` — no second backend,
no second uniform layout. A test drives it through the null backend's real
`beginScene`/`endScene` calls, and a measured gate covers 1k conversions per
frame (p50 6.318 ms in Debug; the ReleaseSafe equivalent is measured in the
bench above at ~0.13 us per resolve+view-projection). This is the third axis
entering the render path without changing what a 2D sprite means.

## First-class runtime scene path

The resolver/camera is no longer an opt-in debug flag in `src/runtime/main.zig`.
Every runtime scene constructs and steps a `Camera3DDriver`: it binds the first
entity carrying the **registered `Camera3D` component** once at load (O(n)
there, O(1) liveness per frame), copies its `Transform3D`/`Transform` into the
camera root node, resolves the parent chain and hands the resulting
`render.Camera` to `beginScene`. An entity named `camera3d` still works as a
legacy marker for older scenes. A scene opts in through **typed scene data** —
no component means the ordinary 2D camera still draws. `--camera3d` remains
only as a headless override for verification:

```
zig build run -- --scene scene-with-camera3d-component.zson --headless --frames 2
[INFO] [runtime] camera3d: scene declares a Camera3D component; 3D-ready path is active
[INFO] frames rendered: 2
```

## Geometry upload

A third render entry point beyond culling and camera conversion:
`render.Mesh3DInstance` carries a full `Mat4` model matrix (the same
`Transform3D.toMat4()` output) plus a packed tint, and
`Renderer.drawMeshes3D()` submits a batch through the backend vtable. The null
backend validates the matrices, accounts the upload and counts one instanced
draw; Dawn runs the same batch through `shaders/mesh3d.wgsl`, a real
boot-created WGSL pipeline with generated cube corners. Measured:
10k instances p50 10.895 ms in Debug, gated at 40 ms in the render suite.

## Real-device verification

`zig build run -- --gpu-smoke --scene <scene-with-Camera3D> --frames 2` on the
dev box (Dawn adapter + display):

```
[INFO] [runtime] camera3d: scene declares a Camera3D component; 3D-ready path is active
[INFO] camera3d: 2 mesh instances drawn through the render pipeline
[INFO] == GPU SMOKE ==
[INFO]   shaders refused by the device: 0 of 6
[INFO]   uncaptured GPU errors this run: 0
[INFO]   OK: the device compiled every shader and raised nothing.
```

The runtime collects registered `Transform3D` rows into a boot-sized (256)
instance array — no frame allocation — and draws them through the same mesh
pipeline only for a scene that opted in with `Camera3D`.

## Headless scene workflow (measured)

`zig build bench` includes a 5,000-transform scene that exercises the first-class
scene path end to end: registered `Transform3D`/`Camera3D` rows →
`Resolver.resolve` → `viewProjection` from the resolved parent → shared
`Culler` → visible set. p50 **0.333 ms**, p99 **0.600 ms** against a 3 ms budget,
with an empty-cull check so an empty scene cannot pass. This is the CPU half of
the same workflow the runtime runs on a real device (see GPU smoke above).


## First-class 3D prefab lifecycle

A scene can now CREATE 3D gameplay objects, not only serialize them:
- editor-core: `session.model.Model.spawn3D(position, name)` and
  `spawnCamera3D(position, name, camera)` go through the normal act path, so a
  prefab drop is undoable and bit-exact in `.zson` (regression test in
  `src/engine/session/model.zig`);
- gameplay: `actor.spawn3d(x, y, z, { name, camera, script })` is a real Lua
  binding with metadata/stubs, driven through a real VM in `test-api`;
- runtime: both fixed component shapes (`Transform3D+Name`, plus `Camera3D`)
  are reserved at boot, so a Lua spawn during Play never allocates an archetype.

Measured: a 32-actor 3D prefab spawn + full undo + full redo is p50
**0.026 ms** / p99 **0.113 ms** against a 2 ms budget (`zig build bench`).


## End-to-end verification

`zig build bench` now includes `Lua 3D scene spawn+undo` (p50 0.070 ms,
p99 1.569 ms): a `.zson` document carrying `Camera3D`/`Transform3D` is decoded,
a REAL Lua VM spawns two more 3D actors through the editor-owned `Spawn3DHooks`
(each becomes an undo act), and the whole group is undone/redone with
`validate()` green. The GPU half is the runtime's `--gpu-smoke` run, which
draws the registered `Transform3D` rows through `mesh3d.wgsl` on the device
with zero GPU errors.

A tilemap audit in the same vein: a layer beyond the boot reservation now
reports `stats.overflowed` instead of panicking with `appendAssumeCapacity`
inside the frame.


## Full editor → runtime → gameplay flow on a real device

A temporary project with a `.zson` scene declaring `Camera3D`/`Transform3D`,
a `project.config` behavior and a Lua module that calls `actor.spawn3d` was run
through the real Dawn backend:

```
[INFO] [runtime] behaviors: 1 script(s) declared
[INFO] [runtime] scene 'game.zson': 2 entities
[INFO] [lua] 3D flow: two actors spawned by Lua
[INFO] [runtime] camera3d: scene declares a Camera3D component; 3D-ready path is active
[INFO] camera3d: 6 mesh instances drawn through the render pipeline
[INFO] == GPU SMOKE ==
[INFO]   shaders refused by the device: 0 of 6
[INFO]   uncaptured GPU errors this run: 0
```

The editor-side half of the same flow (`.zson` load → Lua spawn through
`Spawn3DHooks` → undo/redo → `validate`) is the measured `Lua 3D scene
spawn+undo` bench.


## Editor-runtime-gameplay loop on one document

`--undo-demo` attaches a **borrowed** `session.Model` to the live gameplay
world (`Model.initBorrowed`, deinit frees acts but not the world) and installs
`Spawn3DHooks` before the scene loads. Lua's `actor.spawn3d` therefore records
real acts; after each frame the runtime replays undo+redo and the next frame
draws the same document through Dawn. Validation on the device:

```
[lua] 3D flow: two actors spawned by Lua
[runtime] undo-demo: replayed 2 Lua-authored acts
camera3d: 11 mesh instances drawn through the render pipeline
shaders refused by the device: 0 of 6
uncaptured GPU errors this run: 0
```

The replay runs after `tracker.endFrame()`: `World.despawn` may grow a free-slot
list, and a frame-loop allocation is a panic by design (spec §3.1).


## Complete vertical slice (verified)

A temporary project with a `.zson` scene (`Camera3D` + `Light3D` + a Lua
behavior), `actor.spawn3d` with `Motion3D`, Lua velocity control and
`--undo-demo` was run on the real Dawn adapter:

```
[lua] 3D flow: two actors spawned by Lua
[lua] 3D flow: sphere is sliding on the ground
[runtime] undo-demo: replayed 2 Lua-authored acts
3d sim: 2 bodies, 1 contacts, 1 grounded
camera3d: 120 mesh instances drawn through the render pipeline
shaders refused: 0/6   uncaptured GPU errors: 0
```

That run exposed a real editor-core defect: a spawn act's payload kept the
ORIGINAL handle while redo rebuilt a NEW row, so every undo/redo cycle leaked
one actor (78 bodies after 40 frames). `Model.rebuildEntity` now writes the new
handle back into the payload; a 12-cycle regression test keeps the entity count
constant.


## Full registered workflow (measured)

`zig build bench` includes a 500-actor scene that runs the complete editor /
runtime chain in one cycle: `saveDocument` → `loadDocument` → a 16-actor
prefab transaction → undo + redo → `System3D.step` → `Light3D` shading →
frustum cull. p50 **46.913 ms**, p99 **83.200 ms** against 50/150 ms budgets.
The number is dominated by canonical `.zson` save/load, which is honest: a full
document round trip is not free, and the budget makes a regression visible.

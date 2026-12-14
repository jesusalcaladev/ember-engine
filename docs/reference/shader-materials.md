# Shader materials

**Source:** `src/engine/render/shader_registry.zig`, `src/engine/render/shaders/ember_abi.wgsl`,
`src/engine/render/batcher.zig`, `src/engine/ecs/components/material.zig`
**Plan:** `PLAN_EDITOR_SHADERS_BLUEPRINTS.md` F2/F3

A user shader is **one fragment function**. The engine supplies the vertex
stage, the instanced sprite layout and the three-target fragment output
(colour / light-layer / normal) that the lighting pass requires — the same
contract the stock `sprite.wgsl` implements.

```wgsl
fn ember_fragment(in: FragmentIn) -> FragmentOut {
    var c = in.color * textureSample(atlas_tex, atlas_smp, in.uv);
    let n = ember_tex1_sample(in.uv * 3.0).r;
    if (n < threshold()) { discard; }
    return FragmentOut(c, f32(in.layer) / 255.0, vec4f(0.5, 0.5, 1.0, 0.0));
}
```

## Assembly (`shader_registry.assemble`)

The WGSL the backend compiles is, in order:

1. `ember_abi.wgsl` — `Globals` (view-projection, texel, inverse, game
   `time`), atlas/normal bindings at `@group(0)`, per-material bindings at
   `@group(1)` (16-float param block, extra texture `tex1`, sampler), the
   instanced vertex stage and the stock fragment wrapper's inputs.
2. **Generated accessors** — one function per schema param:
   `threshold() -> f32`, `edge_color() -> vec4f`, …
3. The user source (must define `fn ember_fragment`, else
   `error.MissingEntry` before Dawn ever sees it).
4. The stock fragment wrapper: shape mask, texel inset, alpha-gradient
   normal computation, then calls `ember_fragment`.

Determinism: `ember_time()` is the fixed-step game clock, never wall clock
(spec §6).

## Schema (the params contract)

A `Shader` `.ember` resource declares its uniforms:

```
params = [ { name = "threshold", kind = "float", default = 0.35, min = 0.0, max = 1.0 },
           { name = "edge_color", kind = "color", default = (1.0, 0.55, 0.1, 1.0) },
           { name = "noise_tex", kind = "texture", default = "res://noise.png" } ]
```

Kinds: `float`, `vec2`, `vec3`, `vec4`, `color`, `int`, `bool`, `texture`.
Params pack into a 16-float block in declaration order (texture params take
the `tex1` binding instead of slots). Overflow past 16 floats is
`error.ParamOverflow`; a param name must be a plain WGSL identifier and may
not start with `ember_`. The schema is the one source for the generated WGSL
accessors, the packed defaults and the Lua surface — `MaterialInstance`
clamps writes to the declared range. A `Material` resource then binds a
shader to concrete values (see `samples/shader-blueprint-demo/materials/`).

## Registry, slots and batching

`shader_registry.Registry` assigns slots 1–63 (0 is permanently the stock
sprite shader) keyed by hash of the assembled WGSL; re-registering identical
source returns the existing slot. The sprite batcher packs the slot in bits
24–29 of its key, so a sprite batches only with (same texture, same material,
same blend) — 50k sprites under one material stay one draw call. The
`ShaderMaterial.material` component field holds the slot (default 0; scenes
written before F2 decode to stock).

Lua: `material.set_material(self, slot)` / `material.get_material(self)`;
the legacy `material.new/set_params/get_params/get_shader` hook remains for
scene compatibility.

## Visual graph (F3)

`render/shader_graph.zig` compiles a `Shader` resource's `nodes`/`links`
dataflow graph to the same `ember_fragment` source — expression nodes emit
nested WGSL, `ThresholdDiscard` emits a discard statement, exactly one
`Output` node is required. Its output feeds `assemble` unchanged: the graph
is sugar over this contract, not a second shader system.

## GPU runtime

The Dawn backend builds one pipeline per registered slot (group 0 = the
stock sprite bindings, group 1 = the 16-float params + `tex1`), with all
uniform buffers and bind groups pre-created at boot — registration swaps
only the pipeline and, when a texture is bound, that slot's bind group.
`Renderer2D` tracks material slots in a parallel array (filled only when a
material is registered, so stock scenes pay nothing) and the backend draws
material runs inside the single scene pass, stable-sorted by
(layer, material, atlas slot) with counting sorts. An unregistered slot
falls back to the stock pipeline per run.

At startup the runtime loads `materials/*.ember` (sorted by filename, so
slot assignment is deterministic), resolves each `shader` path and its
companion schema, applies the material's param values, uploads any `tex1`
textures, and enables the emitter lookup when at least one pipeline
registered. From Lua, `material.set_param(self, name, value)` and
`material.set_param4(self, name, x, y, z, w)` write instance params
(schema-clamped) and push the block to the GPU.

The assembled sample shader (`samples/shader-blueprint-demo/`) is
tint-validated end to end; a shader that fails to compile at registration
logs and renders stock instead of failing the frame.

See also: [`resource-format.md`](resource-format.md),
[`components/ShaderMaterial.md`](components/ShaderMaterial.md).

# ShaderMaterial — component id 5

**Registry name:** `ShaderMaterial` · **id:** 5
**Source:** `src/engine/ecs/components/material.zig`

**What it is:** a shared custom-shader hook, held on its own entity so many sprites can share one material.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `shader` | `u16` | `0` | Legacy index into the runtime's shader table. 0 is the stock sprite shader |
| `params` | `[4]f32` | `{0,0,0,0}` | Legacy four floats (see the Lua surface below) |
| `owner_scene` | `SceneId` | `0` | The entity whose material this is, for the inspector |
| `material` | `u32` | `0` | F2: runtime slot of a `.ember` `Material` resource (0 = stock). Appended last with a default, so pre-F2 scenes decode to the stock look |

**Driven by:** the shader registry and the sprite batcher. `render/shader_registry.zig`
assembles user WGSL (prelude + schema accessors + user `ember_fragment` + stock wrapper)
and packs per-material uniforms; `render/batcher.zig` carries the material slot in the
batch key (bits 24–29, 0 = stock) so sprites batch per (texture, material, blend).
An unknown or uncompilable slot falls back to the stock sprite shader — a scene
referencing a material the build lacks must still render.

**Lua:** `material.new(self, shader)`, `material.set_params(self, p0..p3)`,
`material.get_params(self)`, `material.get_shader(self)`,
`material.set_material(self, slot)`, `material.get_material(self) -> number`.

**Connects to:** [`shader-materials.md`](../shader-materials.md) (ABI, schema, registry)
and [`resource-format.md`](../resource-format.md) (the `.ember` document that declares
a `Material`/`Shader`).

**Gotcha:** the legacy `shader`/`params` fields predate the registry system and are kept
for scene compatibility; new work binds `material` slots. Setting a non-zero `material`
whose slot was never registered renders with the stock shader.

---

## Behaviour and timing

Uniform values are packed at load time from the shader schema (16 floats, std140 order);
nothing here allocates or creates GPU objects inside the frame (spec §3).

---

← [Component index](README.md) · [Registry mechanics](../ecs-components.md) · [Lua API](../script-lua-api.md)

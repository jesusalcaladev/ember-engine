# DirectionalLight2D — component id 16

**Registry name:** `DirectionalLight2D` · **id:** 16


**What it is:** the sun. No falloff: everything is lit equally and `angle` is the direction the light *travels*. It exists because a point light with a huge radius is dark at the far end of the screen — a sun is not anywhere.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `base` | `LightBase` | `{}` | The shared light fields |
| `angle` | `f32` | `0` | The direction the light **travels**, radians. 0 is to the right |
| `height` | `f32` | `0.5` | 0..1 elevation dial: `elevation = height · 90°`. Shadows are `caster_height / tan(elevation)` long, so 0.5 (45°) makes a shadow exactly as long as its caster and 1.0 casts none. Inspector: **Elevation** |
| `max_distance` | `f32` | `0` | How far it reaches. 0 = unbounded |

**Driven by:** `render/light.zig`.

**Lua:** `directional.new(self)`, `directional.set_angle(self, radians)`, `directional.set_height(self, h)`.

**Gotcha:** `angle` is the direction of **travel**, not the direction it points — a sun at 0 shines right, so shadows fall left.

**Gotcha:** the sun's shadows are **parallel**, not radial: they are built as a projected mask indexed by world position, not swept from the centre of the view. Two identical walls at opposite ends of the screen cast the same shadow.

---

---

← [Component index](README.md) · [Registry mechanics](../ecs-components.md) · [Lua API](../script-lua-api.md)

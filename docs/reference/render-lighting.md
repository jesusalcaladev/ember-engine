# 2D lighting model

Ember's lighting is screen-space and sprite-driven. There is no depth buffer and
no global illumination field: the whole model answers one question — how much
light reaches this pixel of this sprite.

## Pipeline

```
occluders -> occupancy (R8) + height field (base/top per cell)
          -> angular interval map (point/spot, rg16float, 4 rows)
          -> projected sun mask (directional, R8 array, 4 layers)
sprites   -> color (albedo) + layer (R8) + normal (RGBA8: rg normal, b roughness, a strength)
lights    -> light (RGBA16F), one quad per light; a lamp reads its angular
             interval, a sun reads its projected mask
resolve   -> lit = albedo * (ambient + light + bleed) * ao
post      -> bloom / fog / tonemap / tint / fade, SMAA, swapchain
```

Lights accumulate into their **own** buffer. The old model blended them straight
into the albedo, which made it impossible to blur the light without smearing the
art, and impossible to let contact occlusion multiply only the ground.

## Normals: derived, or authored per atlas

There are two sources for a tangent normal, and the authored one wins where it
exists.

**Derived (no authoring).** `Sprite.normal_strength` (inspector: *Normal
Strength*, 0..2, default 1) controls a normal derived from the sprite's **own
alpha** in the sprite shader: four taps left/right/up/down, clamped to the
sprite's atlas rect so packed neighbours never bleed in. 0 is the flat/legacy
look; 2 is an exaggerated, painterly look. A sprite with no companion texture
is lit exactly as it was before authored normals existed.

**Authored (per atlas page).** A normal map packed beside its albedo gives the
whole page real relief: every sprite drawn from that image gets it, not only the
one a script touched. The atlas page's layout is

| Channel | Meaning |
|---|---|
| R, G | tangent normal xy, encoded `n * 0.5 + 0.5` |
| B | the page material's **roughness**, 0 = mirror, 1 = matte |
| A | 255 where a normal was authored; 0 for the flat filler |

A is why the feature is opt-in without a second shader: the sprite pass falls
back to the alpha-derived normal wherever it is zero. The filler texel is
`(128, 128, 255, 0)`, so an atlas that never authored a normal costs one 1x1
texture and changes nothing.

Roughness is a **page** value, not a per-texel one. Standard normal maps store
the normal's z in blue, so trusting it would make every authored surface
perfectly matte; the loader replaces B with the material roughness. The page is
the material, so a mirror and a wool coat are two pages.

```lua
-- hero.normal.png is picked up automatically; 0.25 is the page roughness
sprite.set_image(self, "assets/sprites/hero.png", 0.25)
```

## Diffuse and specular

The light shader decodes the tangent normal, adds an implicit `nz`, and applies
a half-Lambert wrap (`((N·L + 0.5) / 1.5)^1.5`) so back-facing texels are dim,
not black.

Specular is Blinn-Phong against a viewer straight on `(0, 0, 1)` — a 2D scene has
no depth buffer to derive a view vector from, and a camera-derived one would
slide the highlight as the camera pans:

```
H          = normalize(L + V)
shininess  = max(2 / roughness^4 - 2, 0)
specular  += lighting.specular * pow(max(N·H, 0), shininess)
```

The lobe is **not** energy-normalized by `(n+8)/8π`. That factor is right in a
full BRDF integral and a spike of ~800 at roughness 0.1 in a single-sample 2D
pass, which clips every mirror to white. Instead the lobe stays in `0..1` and
`lighting.specular` is the amplitude, so roughness changes the **width** of the
highlight and the dial changes its brightness.

The reference implementation of every term is `light.zig`'s `sampleSurface`:
the WGSL mirrors it, and it is tested headless — the normal is the input in both.

## Look dials

## The 2.5D height model

The play plane is `(x, y)`; Z comes out of the screen. Occluders are vertical
extrusions with a base and a top, and every shadow length follows from those two
numbers:

| Light | Shadow of a caster occupying `[base, top]` at distance `t` |
|---|---|
| Directional (`height` 0..1 = elevation dial) | starts at `t + base·cot(e)`, ends at `t + top·cot(e)` — parallel for every caster on screen |
| Point / spot (`height` = Z of the lamp) | shadow of a vertical segment at `t`: from `t·zL/(zL-base)` to `t·zL/(zL-top)` |

So a 100-unit wall at 45° casts exactly 100 units of shadow, at 63.4° it casts
50, and at 26.6° it casts 200. Raising the sun shortens every shadow; rotating
its azimuth rotates them; two identical walls anywhere on screen cast the same,
parallel shadow. `zL = 0` (a lamp with no height) keeps the legacy rule: the
shadow starts at the caster and runs to the edge of the light's reach.

`DirectionalLight2D.height` keeps its name, its 0..1 range and its direction of
effect (up = shorter shadows) so `.zson` files and Lua scripts keep working; the
inspector labels it **Elevation**. The `height` it stores is the elevation dial
`e = height · 90°`.

## Automatic shadows

A sprite with `LightOccluder2D` (default mode `auto_sdf`) casts a shadow in its
alpha silhouette, not its bounding box. The atlas upload hook turns alpha into a
1-byte coverage mask once, at load; the driver rasterizes that into the
occupancy grid, and into a per-cell **height field** (`base`, `top`) built from
`LightOccluder2D.height` / `.base` — `height = -1` is automatic: the sprite's
visual height for `auto_sdf`, `lighting.default_occluder_height` for a manual
polygon.

The two consumers of the height field are different on purpose:

- **Lamps** sweep a 1D map indexed by the angle from the light. Each texel is an
  `[start, end]` interval in `rg16float` — two values because a 2.5D shadow has
  a length. Penumbra comes from filtering neighbouring angles and from the
  interval's own edges.
- **The sun** cannot use that map at all: its rays are parallel, so there is no
  "angle from the light". Directional shadow channels build a projected 2D mask
  (R8, 512², one texture-array layer per channel) by marching each cell back
  along `-direction` through the caster's projected depth range. The light
  shader indexes it by world position, which is what makes the shadows parallel
  rather than radial.

`alpha_threshold` moves the silhouette edge; `off/low/medium/high` and the
automatic tier trade angular samples and mask resolution for cost. A static
scene rebuilds nothing: both maps are keyed by a hash of the occluders, the
casters' heights, the light's position/angle and the elevation.

## Look dials

*Lighting* tab of the inspector:

| Dial | Meaning |
|---|---|
| Ambient / Ambient RGB | Flat floor so shadowed areas are never black |
| Fake Bounce | Low-intensity, unshadowed ambient opposite each key light, tinted by the scene |
| Light Bleed | Half-res blur of the light buffer added back — scatter without smearing albedo |
| Contact AO | Darkening under occupied sprites, derived from their alpha coverage |
| Normal Strength | Default relief strength; the per-sprite value overrides it |
| Specular | Amplitude of the specular highlight, 0 (default) off. The width is the atlas material's roughness |

Two more values decide how tall an unauthored occluder is and where a sunset's
shadow stops: `lighting.default_occluder_height` (64) and
`lighting.max_shadow_length` (4096).

The same values live in `project.config`'s `[lighting]` section for
exported games. Both backends implement every pass; `backend_null` counts them
so headless tests can tell a lit scene from an unassembled one.

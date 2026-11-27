# 2D lighting model

Ember's lighting is screen-space and sprite-driven. There is no depth buffer and
no global illumination field: the whole model answers one question — how much
light reaches this pixel of this sprite.

## Pipeline

```
sprites  -> color (albedo) + layer (R8) + normal (RGBA8)
lights   -> light (RGBA16F), one quad per light, against the 1D shadow map
ao       -> half-res blur of the normal attachment's occupancy channel
bleed    -> half-res separable blur of the light buffer
resolve  -> lit = albedo * (ambient + light + bleed) * ao
post     -> bloom / fog / tonemap / tint / fade, SMAA, swapchain
```

Lights accumulate into their **own** buffer. The old model blended them straight
into the albedo, which made it impossible to blur the light without smearing the
art, and impossible to let contact occlusion multiply only the ground.

## Normals without authoring

`Sprite.normal_strength` (inspector: *Normal Strength*, 0..2, default 1) controls
a normal derived from the sprite's **own alpha** in the sprite shader: four taps
left/right/up/down, clamped to the sprite's atlas rect so packed neighbours
never bleed in. 0 is the flat/legacy look; 2 is an exaggerated, painterly look.
No companion texture and no import step are required.

The light shader decodes the tangent normal, adds an implicit `nz`, and applies
a half-Lambert wrap (`((N·L + 0.5) / 1.5)^1.5`) so back-facing texels are dim,
not black. Directional lights use their existing `height` as the light's
elevation; point and spot lights use a small elevation packed into the light
instance's flags.

## Automatic shadows

A sprite with `LightOccluder2D` (default mode `auto_sdf`) casts a shadow in its
alpha silhouette, not its bounding box. The atlas upload hook turns alpha into a
1-byte coverage mask once, at load; the driver rasterizes that into the
occupancy grid and sweeps one 1D shadow map per channel (first blocker
proximity per angle). Penumbra comes from filtering neighbouring angles.
`alpha_threshold` moves the silhouette edge; `off/low/medium/high` and the
automatic tier trade angular samples and mask resolution for cost.

## Look dials

*Lighting* tab of the inspector:

| Dial | Meaning |
|---|---|
| Ambient / Ambient RGB | Flat floor so shadowed areas are never black |
| Fake Bounce | Low-intensity, unshadowed ambient opposite each key light, tinted by the scene |
| Light Bleed | Half-res blur of the light buffer added back — scatter without smearing albedo |
| Contact AO | Darkening under occupied sprites, derived from their alpha coverage |
| Normal Strength | Default relief strength; the per-sprite value overrides it |

The same five values live in `project.config`'s `[lighting]` section for
exported games. Both backends implement every pass; `backend_null` counts them
so headless tests can tell a lit scene from an unassembled one.

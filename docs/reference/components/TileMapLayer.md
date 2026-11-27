# TileMapLayer — a chunked grid of tiles

**Registry name:** `TileMapLayer` · **id 28** · `src/engine/ecs/components/tilemap.zig`

The component is registered (append-only id 28) and wired end to end: the recipe lives
here, the tiles live in `ecs.tilemap.Store`, `render/tilemap.zig` draws the visible
chunks, `physics/tilemap.zig` builds one static body per solid tile, and the
`tilemap.*` Lua module drives it. See [the tilemap guide](../tilemap.md).

Older revisions of this page — and some comments still in the tree — called it
"M15 PARKED". That is stale: the five M15 commits at HEAD registered the component
and installed the module.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `tileset_guid` | `AssetGUID` | `.{ .value = 0 }` | The palette it draws from |
| `layer` | `u16` | `0` | The render layer |
| `z_offset` | `f32` | `0.0` | A parallax offset inside the layer |
| `physics_enabled` | `bool` | `false` | Whether it collides |
| `tile_size_override` | `f32` | `0.0` | 0 = use the TileSet default |
| `default_flip_x` | `bool` | `false` | The default flip for new tiles |
| `default_flip_y` | `bool` | `false` | The default flip for new tiles |
| `_reserved` | `[3]u8` | zeroed | Reserved |

---

← [Component index](README.md) · [Registry mechanics](../ecs-components.md)

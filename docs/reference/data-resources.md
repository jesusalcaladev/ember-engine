# Gameplay data resources

**Source:** `src/engine/script/data.zig`, `src/engine/assets/resource.zig`
**Plan:** `PLAN_EDITOR_SHADERS_BLUEPRINTS.md` F8

Designer/gameplay data — animal stats, mission definitions, item tables —
lives in `.ember` documents of type `Data`: the same canonical format as
materials and blueprints ([`resource-format.md`](resource-format.md)), with
arbitrary typed fields. One file per record; related records reference each
other by path in `deps`.

```
; Ember Resource 1
uid = "asset_00000000000000fa"
type = "Data"
version = 1
name = "Red Fox"
stats = { speed = 6.5, hunger_rate = 0.4 }
diet = ["berries", "voles", "rabbits"]
home = { biome = "pine_forest", burrow_depth_m = 1.2 }
```

Worked samples: `samples/shader-blueprint-demo/data/animals/fox.ember` and
`data/missions/first_steps.ember` (a mission whose `steps` are nested tables
with `kind`/`who`/`count` fields a quest runtime can switch on).

## From Lua

`data.get(path)` parses on first use, caches the document, and returns it as
a nested Lua table — tables stay tables, arrays stay arrays (1-based),
vectors become arrays, typed sub-tables gain a `_type` field. The result
also carries `uid`, `type` and `version`. `data.has(path)` reports whether a
resource exists and parses. Missing, broken and uninstalled all read as
`nil`/`false` from `data.get` — the failure is recoverable in gameplay code:

```lua
local fox = data.get("data/animals/fox.ember")
if fox then move_at(fox.stats.speed) end
```

Load in `start`/setup and keep the tables in `self`; conversion allocates
Lua values per call, so `data.get` is not a per-frame API (the actor surface
remains the zero-allocation path, per `spec.md`).

## Loading

The registry (`script.data.Registry`) resolves through a replaceable loader.
The runtime and editor install the filesystem loader at boot (paths are
relative to the working/project directory, `res://` prefix optional); a
`.pak`-mounted export swaps in a VFS loader through the same function
pointer without touching scripts. Until a registry is installed — headless
tests, tools — `data.get` returns nil rather than failing.

See also: [`resource-format.md`](resource-format.md),
[`weaves.md`](weaves.md).

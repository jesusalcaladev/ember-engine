# Weaves (visual scripting)

**Source:** `src/engine/script/blueprint.zig` · **Plan:** `PLAN_EDITOR_SHADERS_BLUEPRINTS.md` F4

A Weave (formerly called Blueprint) is a visual-scripting graph stored as a `.ember` resource
(`type = "Blueprint"`). It **compiles to a plain Lua behavior** — the same
`start`/`update`/`fixed_update`/`on_signal` lifecycle, cached refs, in-Lua
driver and state-preserving hot reload as hand-written Lua (M3). There is
no graph interpreter in the frame: the generated Lua pays exactly what the
equivalent hand-written Lua pays, which is what the frame budget in
`spec.md` is measured against. The generated Lua is the output, not a black
box — it can be read in the script workspace like any behavior.

## Format

```
variables = [ { name = "speed", kind = "float", default = 240.0 } ]
nodes = [
  { id = 1, kind = "EventBeginPlay" },
  { id = 2, kind = "SetVariable", var = "speed", value = 120.0 },
  { id = 3, kind = "EventTick" },
  { id = 4, kind = "MoveBy", dx = "$speed", dy = 0.0, scale_by_dt = true },
]
links = [ { from_node = 1, to_node = 2 }, { from_node = 3, to_node = 4 } ]
```

- **Variables** are typed locals on the behavior's `self` table, initialised
  in `start` from their defaults. A numeric field may be a literal or a
  `"$name"` reference to a declared variable.
- **Exec links** chain from event nodes via the `then` port. `Branch`
  terminates its chain and owns `then`/`else` sub-chains. `Delay` wraps the
  rest of its chain in `self:async(function() … end)` with `self:wait(s)`
  (game-time, resumed on the fixed step — determinism preserved).

## Node catalog (v1)

Events: `EventBeginPlay` → `start`, `EventTick` → `update(dt)`,
`EventFixedUpdate` → `fixed_update(dt)`, `EventOnSignal` → `on_signal(name, payload)`
(with optional `signal = "name"` filter).
Statements: `SetVariable`, `MoveBy` (`dx`, `dy`, optional `scale_by_dt` →
`* dt`), `SetPosition`, `SetSpriteTint`, `SetMaterial` (a `.ember` material
slot), `PlaySound`, `DestroySelf`, `Log`, plus `Branch` and `Delay`.

## Validation (total, before any Lua is emitted)

Unknown kind, duplicate node id or link, dangling link, exec cycle
(including cycles through `Branch` sub-chains), unknown `$variable` and
unreachable nodes are all compile errors carrying the node id in the
diagnostic. A blueprint either compiles clean or not at all — there is no
partial emission and no runtime failure mode for a validated graph.

Worked sample: `samples/shader-blueprint-demo/blueprints/patrol.ember`
(patrol at `speed`, dissolve material swapped in after a delay, zero Lua
written by hand).

See also: [`resource-format.md`](resource-format.md), [`global-scripts.md`](global-scripts.md).

## Editor workspace

The editor's **Blueprint tab** renders the graph: nodes (event nodes
highlighted) positioned by `src/tools/editor/blueprint_layout.zig` —
exec-depth columns, authored `x`/`y` honoured when present — cables as
rotated wire divs, and below the canvas the Lua the compiler generated,
with the compile status in the header. Loading and compilation happen at
boot and on **Recompile**, outside the frame; the graph is drawn from the
same parsed resource the compiler consumed, so what you see is exactly
what will run. Nodes drag by pointer (Escape cancels); on release the new
`x`/`y` are written back into the `.ember` in the preFrame drain
(`assets.resource.setNodePosition`), so authored positions survive reloads
and win over the computed layout. The canvas is fully editable: the
palette row adds nodes, Delete removes the selected node (and its links),
and dragging from a node's right edge rewires it (in shader graphs the
input port is inferred — first free pin). Every structural edit is
written back to the `.ember` in the preFrame drain through
`assets.resource` graph ops and the workspace reloads from the file.

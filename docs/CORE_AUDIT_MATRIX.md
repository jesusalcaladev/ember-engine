# Core audit matrix

**Scope:** every core subsystem, what was audited in this pass, the concrete
defect fixed (if one was found), and the regression that pins it. `green`
means the named test/bench is in the repository and `zig build test` /
`zig build bench` pass. This is a record of evidence, NOT a claim that every
subsystem is exhaustively proven correct.

| Subsystem | Source | Audit / defect fixed | Regression | State |
|---|---|---|---|---|
| Math + fixed loop | `src/engine/core/{math,math3d,loop}.zig` | NaNs/negative dt could freeze the clock; new 3D primitives total on their domain | `loop` NaN guard tests, math3d tests | green |
| ECS registry + components | `ecs/components*.zig` | 3D types appended (ids 29/30) without renumbering; `prev_*` now seeded for registered `Transform3D` | `components.registry` id pin, `components_test` zson round-trip, `world.zig` add-seeding test | green |
| ECS archetype | `ecs/archetype.zig` | `ensureCapacity` was NOT atomic: a failed column growth left `capacity()` ahead of a column's bytes | `archetype growth is atomic when an allocator fails midway` (FailingAllocator) | green |
| ECS query | `ecs/query.zig`, `query_cursor_test.zig` | batch-boundary duplicate rows (found in an earlier pass) | 3-archetype cursor test | green |
| ECS timer + particles | `ecs/timer.zig`, `ecs/components/particle.zig` | NaN dt/elapsed and NaN tint hit undefined behaviour in `@intFromFloat`; now skipped/clamped to finite | non-finite tick test, non-finite colour test | green |
| ECS world | `ecs/world.zig` | spawn/add seeding; 4k-act stress | `adding a Transform seeds…`, `a large editing session keeps…` | green |
| `.zson` | `ecs/zson.zig` | registers new 3D names canonically | `the registered 3D components round-trip through canonical zson` | green |
| Session play at scale | `session/play.zig` | 1k-actor snapshot → mutation → rebuild → hash verified as a measured command | bench `1k Play snapshot+restore p50 22.010 ms` | green |
| Session model / undo | `session/{model,undo}.zig` | forward edits never set `dirty`; transaction label leak paths; 4k-act lockstep; borrowed-world ownership | transaction/dirty tests, `dropRedo`, large-session test, `Model.initBorrowed` test | green |
| Session play | `session/play.zig` | Stop claimed success on a mismatched restore; `errdefer` double-freed the scratch world on the new error path | `Stop reports a snapshot mismatch…` | green |
| Session graph | `session/graph.zig` | 512-node walk ceiling + linear seen list falsely reported reachable states as unreachable | long-chain and wide-fan-out tests | green |
| Physics | `physics/{system,activity,driver}.zig` | `sweepDead` could not clean a despawned body; `removeEntity` removed the wrong shape key | `despawning a body forgets its shape mapping…` | green |
| Audio bus + mixer | `audio/{bus,mixer}.zig` | empty name resolved to unnamed bus; NaN pitch/gain poisoned the mix | bus name/gain tests, `resampleStep` finite test | green |
| Audio bank + stream | `audio/bank.zig` | failed `streamSeek` published stale frames under a new absolute label; now silence | `a failed stream seek goes silent…` | green |
| Audio system | `audio/system.zig` | live `setMasterGain`/`setBusGain` bypassed the bus guard | `non-finite gains are ignored by the live audio system` | green |
| Asset import | `assets/import.zig` | truncated PNG magic was detected but had to be refused at import, never half-loaded | `a truncated image is detected but refused at import…` | green |
| Asset registry | `assets/registry.zig` | `remove()` freed the path key BEFORE `StringHashMap.remove` hashed it (use-after-free) | ordering fixed; registry remove/round-trip tests | green |
| Audio voice/mix | `audio/mixer.zig` | `@intFromFloat(NaN cursor)` is undefined; a corrupt voice position trapped or read an arbitrary frame | `a non-finite sample cursor reads silence…` | green |
| Assets pack + VFS | `assets/{pack,vfs}.zig` | `../` and absolute paths escaped the project root through a pak entry | pack traversal test, VFS sandbox test | green |
| Asset hot reload | `assets/hot_reload.zig` | stale registry hash swallowed the first edit; same-mtime rewrite invisible; unified publish path | `verify catches same-size rewrite`, `watch seeds from file` | green |
| Project config + runtime | `project/{config,schema,runtime}.zig` | NaN/inf validator hole; non-finite input gains | `NonFinite` diagnostics test, runtime resolve tests | green |
| Lua code editor source | `editor/lua_source.zig` | monolithic facade for buffer/parser/diagnostics/completion/format/fold/outline/goto/rename/find | `the single Lua source facade parses, diagnoses, completes and formats` | green |
| Lua ember-lua fast path | `script/bindings.zig`, `script/metadata.zig`, `bench/main.zig` | native batch binding + metadata + stubs + real-VM acceptance; parallel validation with isolated VMs | `ember.batch_move writes many actors…`, determinism test, bench 4k 0.277 ms / parallel 64 0.743 ms | green |
| Real-thread Lua runtime | `core/jobs.zig`, `ecs/snapshot.zig`, `script/commands.zig`, `script/parallel_behaviors.zig` | persistent OS thread pool, read-only ECS snapshots, ordered command buffers, one Lua VM per worker; no shared state | job pool test, snapshot test, command/stale-generation test, real-VM behavior test | green |
| Script VM/sandbox | `script/{vm,bindings,metadata}.zig` | sandbox doc did not match the real whitelist; real-VM test added; 3D bindings + `spawn3d` | `sandbox strips every dynamic-loading…`, `test-api` checks | green |
| Renderer 2D + batcher | `render/{2d,batcher}.zig` | unlocked batcher growth left order/scratch undersized; >64-run table overflow; frustum Culler integrated | two batcher growth tests, 50k cull budget (1.2–1.3x rect) | green |
| Tilemap | `render/tilemap.zig` | layer past boot reservation panicked with `appendAssumeCapacity` | `a layer beyond the boot reservation reports overflow…` | green |
| UI draw | `render/ui_draw.zig` | NaN progress value emitted NaN quads | `a non-finite progress value draws only the background…` | green |
| Particles | `render/particles.zig` | non-finite dt poisoned live particle positions | `a non-finite tick leaves particles finite…` | green |
| Render interface + Dawn | `render/{render,backend_dawn,backend_null}.zig` | `Mesh3DInstance` layout pinned at compile time; real `mesh3d.wgsl` instanced pipeline; null backend accounts uploads and detects NaN matrices | render suite + `zig build run -- --gpu-smoke` (0 shaders refused, 0 GPU errors) | green |
| Platform input | `platform/platform.zig` | TextInput overflow/invalid-codepoint/clear coverage added | typed-text test | green |
| Editor document I/O | `session/model.zig` | save/load exact, in-place, resets acts and derived dirty flag | `a 3D document saves and loads exactly…`; bench `2k 3D doc save+load` | green |
| Runtime frame path | `runtime/main.zig` | borrowed Model + Spawn3DHooks before scene load; `--undo-demo` replay after `tracker.endFrame()` | real-device run: 2 Lua acts replayed, 11 mesh instances drawn | green |

## What this matrix does NOT claim

- Exhaustive proof of every branch in Box2D/Dawn/LuaJIT (third-party).

- That UI panels built by the other agents were audited here; this pass stayed
  in `core`, `ecs`, `session`, `physics`, `audio`, `assets`, `project`,
  `script`, `render`, `platform` and `runtime`.

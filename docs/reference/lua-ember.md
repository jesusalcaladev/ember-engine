# ember-lua

**Sources:** `src/engine/script/` (runtime) and `src/engine/editor/lua_source.zig` (the single-file code editor source). Public alias: `engine.lua`.

Ember's Lua layer is exposed as `ember-lua`. It keeps the engine's rules: sandbox by whitelist, no filesystem/process access, metadata-driven bindings, zero allocation in the frame loop, and deterministic simulation.

## Native fast path

`ember.batch_move(bits, xs, ys) -> integer`

Writes N actor positions in ONE Lua→C call. `bits` comes from `actor.entity_bits`, `xs`/`ys` are parallel number arrays. Dead handles and non-finite coordinates are skipped; at most 4096 actors per call. This is the pattern for future bulk bindings: one transition, preallocated buffers, deterministic array order.

## Parallel validation (load time)

`script.lua_parallel.validateAll(allocator, jobs, max_workers)`

Real threads, each with its OWN sandboxed `lua_State`. A `lua_State` is single-threaded, so Ember never shares one across workers or shares mutable ECS state. Workers only compile source text; results are written by job index, so 1 worker and N workers agree exactly. This is for loading/validating scripts, not for mutating the world in parallel.

Measured: 64 chunks in 4 workers, p50 0.902 ms (`zig build bench`, 240 runs).

## Parallel behaviors (opt-in runtime)

Mark a script with `-- @ember-parallel` and run the game with
`--parallel-lua [--parallel-workers N]` or set in `project.config`:

```text
scripts {
  parallel true
  parallel_workers 4
}
```

Marked actors are detached from the shared VM and executed by
`script.parallel_behaviors.Host` on real OS threads (one VM per worker).
Workers read a point-in-time ECS snapshot and write command buffers; the main
thread applies commands in entity-index order before physics. The default path
(no flag / no config / no marker) is unchanged.

## Code editor — the single bone

`engine.editor.lua_source.Source` is the one entry point for the in-engine code editor: buffer, parser, diagnostics, completion, formatting, folding, outline, goto, rename, find. UI panels consume this facade; they do not import `lang/lua/*` by path.

```zig
var src = Source.init(allocator);
defer src.deinit();
try src.set("local hp = 10\n");
var parsed = try src.parse();
defer parsed.deinit(allocator);
const diags = try src.check();
```

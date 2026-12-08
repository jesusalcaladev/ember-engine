# Real-thread Lua runtime (ember-lua)

**Sources:** `src/engine/core/jobs.zig`, `src/engine/ecs/snapshot.zig`, `src/engine/script/commands.zig`, `src/engine/script/parallel_behaviors.zig`, `src/engine/script/lua_parallel.zig`.

## Why this design

LuaJIT does not allow two threads inside the same `lua_State`, and Lua values
cannot be shared between states. Ember therefore uses **one VM per worker**:

1. `core.jobs.ThreadPool` is created at boot with real OS threads. `run()` posts a
   batch of jobs and fences; no thread is created in the frame. Two slots are
   double-buffered: the main thread fills the inactive one and waits for every
   worker to acknowledge the switch before reusing the old one, so a worker can
   never mutate or read counters belonging to a new batch (that race froze
   `zig build bench` at 4095/4096 jobs).
2. `ecs.snapshot.Snapshot` captures a read-only SoA view of the ECS (position,
   velocity, rotation, name, generation) before the parallel phase.
3. Each Lua worker gets its own sandboxed `Vm` and a `Context` whose reads come
   from the snapshot and whose writes go to a `CommandBuffer`.
4. `bindings.registerParallel` installs ONLY snapshot/command/pure bindings in
   that VM. A full `registerAll` would let a worker call `actor.emit`,
   `physics.*` or `audio.*` and race on the live `World`.
5. `script.commands.applyAll` applies all buffers on the main thread, iterating
   entities in index order and checking generations, and leaves the
   `applied`/`rejected` counters on the buffers for the profiler/UI.

The result: real CPU parallelism for Lua behavior logic with the SAME final
world hash as the single-threaded path (spec §6 determinism). Workers never
touch `World`, physics, audio or rendering.

## Current scope

- Reads from the snapshot: `actor.get_position`, `actor.get_velocity`,
  `actor.get_rotation`, `distance_to`, `distance_to_point`,
  `distance_squared_to`, `is_within_radius*`, `direction_to`, `angle_to` and
  the pure `math`/`vec2` sets.
- Writes recorded into the command buffer: `actor.set_position`,
  `actor.set_velocity`, `actor.set_rotation`; non-finite values are dropped.
- `lua_parallel.validateAll`: load-time script compilation on worker VMs.
- `parallel_behaviors.Worker/Batch`: a Lua `M:update(dt)` per actor on real
  threads, with a GC step per worker.

## Not parallel (by design)

World mutation, spawn/despawn, physics, audio and rendering stay on the main
thread. Parallelising them would need a separate deterministic command protocol
and is not enabled without measurements that justify it.

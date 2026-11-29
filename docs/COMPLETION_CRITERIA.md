# Completion criteria for this core pass

**Scope.** The directive is "thinking in 3D, without closing the 3D door, while
the engine remains a strong 2D-first engine". A shipped 3D game is NOT a
criterion. The criteria below are checkable with commands in the repository;
`./scripts/verify-core3d.sh` runs all of them and prints one verdict.

## C1 — Core compiles and every registered test runs

- [x] `zig build test` exits 0; `zig build test --summary all` reports the
      guarded render suite and the collected module suites, not a silently
      empty test binary.
- [x] `zig build` exits 0 (runtime **and** editor, even though the UI work is
      owned by the other agents).

## C2 — No known defect in the audited subsystems is left unfixed

- [x] `docs/CORE_AUDIT_MATRIX.md` names every core subsystem, the defect found,
      and the regression that pins it. Every row is green.
- [x] Bugs found during this pass and fixed with tests: clock NaN freeze,
      archetype partial growth, query cursor duplicates, transaction dirty flag,
      spawn-handle leaks on repeated redo, graph walk ceiling, play snapshot
      mismatch + scratch double-free, physics sweep/index cleanup, non-finite
      bus/mixer/pitch/gain/particle/UI-progress values, pak/VFS path escape,
      registry use-after-free, config validator NaN hole, stream seek failure,
      pack path traversal, batcher growth and run-table overflow, tilemap layer
      overflow, platform text overflow.

## C3 — 3D is a first-class, serializable, exercised layer

- [x] `Transform3D`, `Camera3D`, `Light3D`, `Motion3D` are appended registry
      entries with dense ids, `.zson` names and a round-trip test.
- [x] Lua can spawn and drive them: `actor.spawn3d`, `get/set_position3d`,
      `get/set_camera3d`, `get/set_velocity3d`; metadata, stubs and `test-api`
      drive the real VM.
- [x] Runtime has a scene-driven path: a registered `Camera3D` selects the
      camera, `Light3D` shades the instanced meshes, `Motion3D` is stepped by
      `physics.System3D`, and the editor's undo acts come from the same world
      through `Spawn3DHooks`.
- [x] Dawn executes `mesh3d.wgsl` with a boot-created pipeline, validated by
      `zig build shaders` and exercised on a real adapter with zero GPU errors.

## C4 — Editor-core is a tooling layer, not just tests

- [x] `Model.beginTransaction/commit/abort`, `validate`, borrowed-world attach,
      `saveDocument`/`loadDocument`, and `Model.initBorrowed` are public APIs
      with regression tests.
- [x] A document round trip is byte-exact, resets acts and keeps `dirty`
      consistent; repeated undo/redo never duplicates actors.

## C5 — Every important workflow has a measured budget

- [x] `zig build bench` reports and gates: 1k Play snapshot/restore, 50k cull, 10k world3d+camera,
      2k batch undo+redo, 2k commit+validate, 5k scene3D, 3D prefab,
      Lua spawn+undo, 2k document save/load, 5k collision+light,
      2k motion+collision, and the full 500-actor scene workflow.

## C6 — One reproducible end-to-end run is green

- [x] `./scripts/verify-core3d.sh` runs test, build, stubs, bench and a
      real-device GPU smoke of a temporary project (`.zson` scene + Lua
      behavior + `--undo-demo`), and prints `ALL CORE GATES GREEN`.

## Explicit non-goals (so "done" cannot be misread)

- A full deferred 3D renderer, 3D shadows/GI or a 3D content pipeline.
- Exhaustive proof of third-party Box2D/Dawn/LuaJIT internals.
- UI panels/visual polish — owned by the other agents.

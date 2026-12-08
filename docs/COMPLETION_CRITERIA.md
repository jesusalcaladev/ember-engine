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

## C3 — Future 3D connections are preserved, not a shipped 3D layer

- [x] `core.math3d` remains as pure, allocation-free math (Vec3, Quat, Mat4,
      Aabb3, Ray3, Plane). It is deliberately unused by gameplay; it is the
      door left open for a future 3D milestone, with its own tests.

## C4 — Editor-core is a tooling layer, not just tests

- [x] `Model.beginTransaction/commit/abort`, `validate`, borrowed-world attach,
      `saveDocument`/`loadDocument`, and `Model.initBorrowed` are public APIs
      with regression tests.
- [x] A document round trip is byte-exact, resets acts and keeps `dirty`
      consistent; repeated undo/redo never duplicates actors.

## C5 — Every important workflow has a measured budget

- [x] `zig build bench` reports and gates: 1k Play snapshot/restore, 100k transforms, 10k world3d+camera,
      2k batch undo+redo, 2k commit+validate, 5k scene3D, 3D prefab,
      Lua spawn+undo, 2k document save/load, 5k collision+light,
      2k motion+collision, and the full 500-actor scene workflow.

## C6 — One reproducible end-to-end run is green

- [x] `./scripts/verify-core.sh` runs test, build, stubs and bench, then
      prints `ALL CORE GATES GREEN`.

## Explicit non-goals (so "done" cannot be misread)

- Exhaustive proof of third-party Box2D/Dawn/LuaJIT internals.
- UI panels/visual polish — owned by the other agents.

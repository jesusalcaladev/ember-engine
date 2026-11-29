RECON — QUALITY / TEST RUNNER, SUITES & PROOF (read-only; no files changed, no builds run)

FILES: path:line-range — what it does
- .mission/criteria.json:1-45 — the ONLY graded contract: `zig build test` (id `unit`) and `zig build` (id `build`), both `exit0`, 120 s timeout each. No UI/DUX criterion is graded.
- AGENT.md:67-77 (§4) — documented commands: `zig build test`, `test-script`, `test-api`, `bench`, `stubs`.
- build.zig:707-729 — `shaders` step: 8 WGSL files validated with vendored `libs/dawn/build/tint`.
- build.zig:732-736 — aggregate `test` step; depends on `shaders` first.
- build.zig:742-796 — headless `addTest` modules: editor core, session, core, ecs, project, script, physics, audio, assets, platform.
- build.zig:801-811 — `project_hook.zig` glue tests.
- build.zig:813-867 — native Lua runners `ember-api-test` + `ember-m3-test` (ReleaseSafe executables, real VM; `zig test` segfaults with LuaJIT's longjmp).
- build.zig:972-978 — editor tools tests via `editor_ui_mod` (`src/tools/editor/main.zig` root).
- build.zig:1004-1030 — comptime tripwire: `render_test_root` must end in `render/test_root.zig`.
- build.zig:1058-1067 — `test-light`, also wired into `test`.
- build.zig:884-885 — `stubs` step; `meta/ember.lua` drift gate is a manual `git diff`, not part of `test`.
- build.zig:460-656 — `bench`, `bench-audio`, `bench-light`, `bench-physics`, `bench-openworld`, `bench-steer`; separate from `test`.
- build.zig:25-32 — default `optimize` is `.debug` (benches pin ReleaseSafe) to fit the cold-build budget.
- docs/UNIT_TEST_VERIFICATION.md:1-81, docs/BUILD_AUDIT.md:1-..., UI_QUALITY_AUDIT.md:9-17,63-67 — verification/audit records; graded status table.
- .mission/evidence/unit.txt:1-165 (exit 0, 2489 ms) and .mission/evidence/build.txt:1-... (exit 0, 2643 ms) — recorded green evidence.
- scripts/warm-cache.sh:1-35 — idempotent cache warm-up; cold build ~60-70 s, warm ~1 s.
- src/engine/render/test_root.zig:1-97,163-206 — anti-vacuity tripwire + explicit per-file references, written after a real incident where 85 tests compiled but 1 ran.
- src/engine/ui/test_root.zig:1-55 — headless UI test root; `refAllDecls` collection; line 16-18 is a STALE comment about a "filter" that no longer exists in build.zig.
- src/engine/assets/root.zig:86-99 — assets test root with NO `refAllDecls` (`:89` "// no ref"); only `assets_test.zig` touched; `tileset.zig` (3 tests) documented as uncollectable.
- src/engine/assets/assets_test.zig:30-34 (hardcoded `/tmp/opencode` + global `temp_seq`), :64-67 (VACUOUS self-comparison), :86-104 (budget/LRU tests).
- src/engine/assets/hot_reload.zig:228-232, src/engine/assets/vfs.zig:159-165 — same `/tmp/opencode` + counter pattern.
- src/engine/editor/external.zig:335-336,361-362 — fixed `/tmp/opencode` stamp/diagnostics paths.
- src/tools/editor/main.zig:1715-1730 — editor test collection block; omits `shell.zig`, `audio_panel.zig`, `curve_panel.zig`, `new_project.zig`, `code_pane.zig`.
- src/tools/editor/shell.zig:169 (`pub fn layout`), :645/:653 (command match), :1742-1768 (`fileName`/`playLabel`/`playColor`), 2555 lines — docking shell: ZERO tests.
- src/tools/editor/hierarchy.zig:145,166,324,375-386 — pure filter/row/extension helpers: ZERO tests.
- src/tools/editor/audio_panel.zig (303 lines), script_contexts.zig (414 lines), src/engine/ui/cimgui.zig (806 lines) — no tests.
- src/engine/project/tests.zig:122; core/json.zig:209-210; core/log.zig:109,116; core/trace.zig:264,271; render/font.zig:413-418; render/ui_draw.zig:516-521 — `error.SkipZigTest` on missing file/fixture (silent pass).
- libs/fonts.commit:1-... + libs/fonts/: present locally but NOT git-tracked (`git ls-files libs/fonts` empty) → font/text tests skip on a clean checkout.
- src/engine/script/behavior.zig:1768 — PID-based `/tmp/ember-save-test-*` dir.
- No `.github/` workflow exists (only vendored `libs/glfw/.appveyor.yml`); the documented "CI gate" is aspirational.

CURRENT BEHAVIOR
- No `test/`, `tests/`, `Makefile`, `package.json` or `pyproject.toml`. The entire test runner is `build.zig`.
- Both graded checks are GREEN on the warm `.zig-cache` (unit 2489 ms, build 2643 ms). `zig build test` = shader validation + 12 `addTest` modules + 2 native Lua runners.
- Zig's test runner is SILENT on success: `.mission/evidence/unit.txt` contains only Lua output (`== M3 API acceptance: all green ==`, `all 19 checks + 5 FSM + 7 steering scenarios passed`) and NO per-module "N passed" lines. A suite that stops being collected therefore looks identical to a passing one in graded output.
- ~1067 `test` declarations across ~150 files (static grep; includes `test {` roots). Strong coverage in render (40 in light.zig), scripting (32 behavior.zig), core/math (32), project (31), editor language server (lexer/parser/complete/diagnostics), UI widgets, physics, audio, session/undo.
- Focused steps exist: `test-project`, `test-script`, `test-assets`, `test-api`, `test-light`, `test-ui`, `shaders`, `bench*`, `stubs`. There is NO `test-editor` step — editor panel logic runs only in the aggregate.
- Anti-vacuity guards are real and were earned by a past bug: `build.zig:1026-1030` (path guard) + `test_root.zig:163-206` (compile-time type-name guard). No equivalent guard exists for assets, editor panels or UI.
- Proof chain today: graded checks + `.mission/evidence/*.txt` + verification docs; benches and stub drift are manual/aspirational, not graded.

CONSTRAINTS
- Zig 0.17: no `@cImport`, no `a ** b`, no `bufPrintZ`; translate-c + `core/{type_info,fmt}_compat.zig`.
- Tests must be headless (no window/GPU/display); live Lua VM checks must be executables, never `zig test`.
- Module boundary is load-bearing: a file may belong to only ONE module; Zig collects tests only from the ROOT module's referenced files; `refAllDecls` does NOT recurse.
- Both graded checks must stay `exit0` within 120 s. Default is `.debug`; cold ~60-70 s. NEVER delete `.zig-cache`; use `bash scripts/warm-cache.sh`.
- spec.md budgets: frame ≤7 ms p50, editor overlay ≤2 ms, zero allocations in frame loop, bit-exact `.zson`, one process/one window.
- AGENT.md: component registry append-only (dense ids = `.zson` encoding); never hand-edit `meta/ember.lua` (generated by `zig build stubs`); a Lua binding = binding + `registered_names` + metadata + regenerated stubs; every doc API must exist in `src/engine/script/metadata.zig`.

PROPOSED CHECKS (deterministic, safe, run from workspace root; red now → green after the matching task)
CHECK: id=assets-collected | cmd=grep -q 'std.testing.refAllDecls(@This())' src/engine/assets/root.zig | expect=exit0
CHECK: id=asset-suite-truthful | cmd=test "$(grep -Fc 'assets.AssetGUID.fromPath("sprites/dot.png").value' src/engine/assets/assets_test.zig)" -eq 1 && ! grep -q '/tmp/opencode' src/engine/assets/assets_test.zig | expect=exit0
CHECK: id=no-hardcoded-tmp-assets | cmd=! grep -rq '/tmp/opencode' src/engine/assets/hot_reload.zig src/engine/assets/vfs.zig | expect=exit0
CHECK: id=no-hardcoded-tmp-editor | cmd=! grep -rq '/tmp/opencode' src/engine/editor/external.zig | expect=exit0
CHECK: id=editor-suite-step | cmd=zig build test-editor | expect=exit0
CHECK: id=shell-tests-present | cmd=grep -q 'test "shell:' src/tools/editor/shell.zig | expect=exit0
CHECK: id=hierarchy-tests-present | cmd=grep -q 'test "hierarchy:' src/tools/editor/hierarchy.zig | expect=exit0
CHECK: id=all-suites-still-green | cmd=zig build test | expect=exit0
CHECK: id=build-still-green | cmd=zig build | expect=exit0
CHECK: id=shaders-validate | cmd=zig build shaders | expect=exit0
CHECK: id=stubs-no-drift | cmd=zig build stubs && git diff --exit-code -- meta/ember.lua | expect=exit0

PROPOSED TASKS (one subagent turn each; disjoint files; every task names a check id)
TASK: subject=Collect the per-file asset suites from the assets test root | files=src/engine/assets/root.zig | check=assets-collected
TASK: subject=Replace the tautological GUID self-comparison and make the asset E2E temp paths portable | fi

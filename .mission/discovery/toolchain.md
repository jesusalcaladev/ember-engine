RECON — toolchain / manifests / installability (read-only; nothing written)

FILES
build.zig.zon:1-13 — Zig package manifest: name `ember_engine`, version 0.0.1, single dependency `translate_c` (git+https://codeberg.org/ziglang/translate-c?ref=zig-0.17.x#cfac21f3199b2b02ce3fd7db652aa456421fe4ab, hash translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx), `minimum_zig_version = "0.17.0"`, paths {""}, fingerprint.
build.zig:1-12 — build entry; Zig 0.17 has no `@cImport`, uses translate_c.Translator; `addUserArgs` helper centralises 0.17's `addPassthruArgs`.
build.zig:14-32 — standard target options; option `optimize` DEFAULTS TO `.debug` explicitly so cold builds fit the 120 s CI budget; benches pin ReleaseSafe.
build.zig:39-61 — `-Dsteering` feature flag (default true) + options module.
build.zig:63-117 — core/type_info/fmt_compat/ecs modules; translate-c of Box2D headers with `-I./libs/box2d/install/include`.
build.zig:122-209 — physics/assets/audio modules; C translation units stb_image_impl.c, stb_truetype_impl.c, miniaudio_impl.c; links libm.
build.zig:211-265 — render/script modules; Box2D static lib from libs/box2d/install/lib; system LuaJIT from the absolute path `/usr/include/luajit-2.1`, links `luajit-5.1`.
build.zig:267-411 — project/session/engine modules; Dawn lib paths + rpaths from libs/dawn/build/src/dawn{,/native}; links dawn_proc, dawn_native, X11.
build.zig:424-459 — 24 GLFW C sources (-D_GLFW_X11), X11/Xrandr/Xcursor/Xinerama/Xi/m/dl/pthread; `ember` executable installed by default.
build.zig:461-690 — bench steps (bench, bench-audio, bench-animation, bench-light, bench-physics, bench-openworld, bench-steer), `run`, `profile` — dev tools deliberately OFF the default install.
build.zig:691-729 — `shaders` step: validates 8 WGSL files with `libs/dawn/build/tint`; an unlisted shader is unchecked, not silently validated.
build.zig:732-1068 — `test` step wires editor, session, core, ecs, project, script, physics, audio, assets, platform, hook, api acceptance, m3 and render suites; dedicated steps test-project/test-script/test-assets/test-api/test-light; comptime guard at 1026-1030 forbids moving render/test_root.zig out of src/engine/render/.
build.zig:1069-1150 — `ui_mod`: separate module with link_libcpp, compiles imgui.cpp/imgui_draw.cpp/imgui_tables.cpp/imgui_widgets.cpp + imgui_impl_wgpu.cpp + ember_imgui_shim.cpp as C++ with IMGUI_IMPL_WEBGPU_BACKEND_DAWN/IMGUI_ENABLE_DOCKING; pinned header copied to src/engine/ui/cimgui/pinned_imgui.h via a declared side-effect step (1174-1185).
build.zig:1151-1254 — editor_ui_mod imports UI/editor, `editor`/`editor-only`/`run-editor`/`ui-demo` steps, headless `ui_test_mod`, `test-ui` step and its inclusion in `test`.
build.zig:1256-1286 — `copyPlatformSources` helper shared by editor UI and UI gallery (prevents duplicate GLFW symbol errors).
skills-lock.json:1-19 — skills pins only: create-ui @ Unity-Technologies/skills 8974588c…, imgui-ui-ux-engineering @ muhosekerci 97e7afd…; not a build input.
DEPENDENCIES.md:1-28 — dependency table; STALE: lines 18-25 still list Box2D v3, LuaJIT, Dear ImGui, ImGuizmo as "Planned for later milestones (not fetched yet)" although all are now fetched and linked by build.zig.
libs/bootstrap.sh:1-140 — idempotent bootstrap; local cmake/ninja/venv in .tools/, GLFW tag 3.4, Dawn/Box2D/ImGui pins verified, editor fonts; requires network on first run.
libs/{dawn,box2d,miniaudio,imgui}.commit, libs/imgui.tag — pins: Dawn e5e4a685c9cc53473a458995c4ba5c8f68cec21a, Box2D v3.1.0, miniaudio 9634bedb5b5a2ca38c1ee7108a9358a4e233f14d, ImGui b48d1afbe8ee8b238e2961dc363a949dd7304e23 @ tag v1.92.9b-docking; fonts.commit Inter 4.1 + JetBrains Mono 2.304.
README.md:70-131 — documented commands (`bash libs/bootstrap.sh`, `zig build test`, `zig build run`, `zig build bench`, profiler), Debug default rationale, two-binary default install, cache guidance.
scripts/warm-cache.sh:1-35 — runs `zig build` + `zig build test` to warm .zig-cache; ~63 s cold, ~1 s warm per docs.
UI_QUALITY_AUDIT.md:9-67 — UI/editor review: graded status, already-good surfaces, five ordered open gaps, improvement guard.
docs/BUILD_AUDIT.md — recorded build-time fix history.
.mission/criteria.json:1-45 — ONLY graded checks: `unit` = `zig build test` (exit0, 120 s) and `build` = `zig build` (exit0, 120 s).
.gitignore:1-35 — .zig-cache/, zig-out/, .tools/, fetched libs/ ignored; pins committed.
NO package.json, package-lock.json, go.mod, Cargo.toml or pyproject.toml exists in this repository — this is a Zig project; no lint/typecheck script exists in scripts/ (only warm-cache.sh).

CURRENT BEHAVIOR
- Toolchain: zig 0.17.0 (mise shim at /home/jesusalcala/.local/share/mise/shims/zig); translate_c cached in zig-pkg/translate_c-2.0.2-……; aro package also cached.
- `zig build --list-steps` currently lists 26 steps, including test, test-ui, test-light, ui-demo, editor, editor-only, run-editor, bench*, shaders, stubs, bridge, profile.
- Graded commands per criteria.json are `zig build test` and `zig build`, both 120 s timeout; journal records both GREEN (warm: test 0.75 s, build 0.48 s; earlier 2/2 green).
- Default `zig build` installs only `ember` and `ember-editor`; zig-out/bin currently also holds ember-bridge, ember-api-test, ember-m3-test, ember-profile, ember-ui-demo from explicit prior steps.
- Native deps present locally: /usr/include/luajit-2.1, libX11.so.6, libluajit-5.1.so.2, libs/box2d/install/lib/libbox2d.a, libs/dawn/build/tint, libs/dawn/build/src/dawn/libdawn_proc.so, libs/glfw/include/GLFW/glfw3.h, libs/imgui/imgui.h, generated src/engine/ui/cimgui/pinned_imgui.h.
- No lint/typecheck gate: correctness is enforced by `zig build test` (comptime guards + WGSL tint), and `zig build test-api` for the real Lua VM.
- git status shows many UNCOMMITTED modified files (build.zig, README.md, src/engine/ui/*, src/tools/editor/main.zig, physics, project, render, runtime, docs...): concurrent work is in flight; do not overwrite.

CONSTRAINTS
- Zig 0.17 only: no `@cImport`, no `a ** b`, no `std.fmt.bufPrintZ`; use translate-c and src/engine/core/{type_info,fmt}_compat.zig. `minimum_zig_version = "0.17.0"` must stay.
- Both graded checks must exit 0 within 120 s; KEEP .zig-cache (warm with bash scripts/warm-cache.sh). Default `-Doptimize=.debug`, benches pin ReleaseSafe; default install stays only ember + ember-editor.
- ImGui/ImGuizmo/Box2D/LuaJIT are C/C++ or native: ImGui sources must stay in the separate `ui_mod` (link_libcpp); adding them to engine_mod makes headless tests fail to link. editor_ui_mod must not recompile GLFW (375 duplicate symbols historically).
- Build file is top-to-bottom order-sensitive and Zig allows a file in exactly ONE module: moving a declaration/import can produce "file exists in modules 'script' and 'api_meta'" errors. 'script' reaches metadata as its own `api_meta` module.
- render/test_root.zig comptime guard: root must end in `render/test_root.zig`, and the same guarded suite must remain wired into `test` (a silent "1 passed" regression happened here).
- Pins are authoritative: libs/dawn.commit, libs/box2d.commit (tag), libs/miniaudio.commit, libs/imgui.tag + libs/imgui.commit (verified pair), libs/fonts.commit. Never edit meta/ember.lua by hand (generated by `zig build stubs`); adding a binding means binding + registered_names + metadata + regenerated stubs.
- ECS component registry append-only; dense ids are the .zson encoding; .zson must stay bit-exact. spec.md budgets: frame ≤7 ms p50, zero allocations in frame loop, editor overlay ≤2 ms, one process/one window; bench fails on >5 % regression.
- AGENT.md: docs/ only describes the engine; every API named in docs must exist in src/engine/script/metadata.zig.

PROPOSED CHECKS
CHECK: id=toolchain-zig-version | cmd=zig version | expect=contains:0.17.0
CHECK: id=toolchain-package-manifest | cmd=grep -E 'minimum_zig_version|translate_c-2.0.2' build.zig.zon | expect=contains:0.17.0
CHECK: id=toolchain-build-steps | cmd=zig build

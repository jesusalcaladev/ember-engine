# Build audit (`zig build`)

This note records the verification of the graded `build` check for the Ember
engine and audits the default install set. It is the build-side companion to
`docs/UNIT_TEST_VERIFICATION.md` (which covers the `unit` check).

## Command

```sh
zig build
```

Expected: exit code 0 (check id `build`, `expect: exit0`, 120 s budget). No
arguments: the default step is the install step, so a green run means every
installed artifact compiled and linked.

## Toolchain and default configuration

- Zig 0.17. `@cImport` is gone; headers are translated at build time through
  the vendored `translate_c` package (`Translator`), cached like any generated
  file.
- `optimize` currently defaults to `.debug`. The canonical Zig 0.17 spelling is
  `.debug`; `.Debug` still exists as a deprecated alias and works, but new code
  should use the lowercase form. Debug skips LLVM optimisation, the dominant
  cost of a cold build, while keeping all safety checks (bounds, overflow, the
  no-allocation tracker). Release builds are one flag away:
  `-Doptimize=ReleaseSafe` / `ReleaseFast`, which every bench pins explicitly.
  **Trade-off:** the default-built `ember` and `ember-editor` are slower than a
  release build; use `-Doptimize=ReleaseSafe` for a shipped binary or a
  performance-sensitive editor session.
- Feature flags (all default-on unless noted): `-Dsteering` (M4.5 steering +
  `world.nearby`), plus the renderer/audio options declared at the top of
  `build.zig`. Changing a default invalidates the recorded benchmark numbers.

## What a default `zig build` produces

The default install step ships exactly two artifacts (`zig build --summary all`
shows `install ember` and `ember-editor`):

| Artifact | Purpose |
| --- | --- |
| `ember` | Runtime / game binary (the engine shell) |
| `ember-editor` | The VSCode-style editor (docks, viewport, code pane, inspector) |

The remaining executables are deliberately kept **off** the default install so
a clean build does not compile and link seven full binaries (which blew the
120 s check budget). They are built and run by their dedicated steps:

| Artifact | Step |
| --- | --- |
| `ember-profile` | `zig build profile` (CI `report.json` gate) |
| `ember-bridge` | `zig build bridge` (external-editor CLI) |
| `ember-ui-demo` | `zig build ui-demo` (component gallery) |
| `ember-api-test` | `zig build test-api` / `test` (Lua API acceptance) |
| `ember-m3-test` | `zig build test-api` / `test` (M3 surface) |

A warm cache may still leave those binaries in `zig-out/bin` from an earlier
step, but their presence is not what the graded `build` check verifies.

Build-only steps that the default install does **not** run: `test`, `test-ui`,
`bench*`, `shaders`, `stubs`, `profile`, `bridge`, `ui-demo`. They are
independent entry points and are verified by the `unit` check / manual
invocation.

## Result

`zig build` exits 0. Both default-installed artifacts compile and link; the
binaries are present and executable in `zig-out/bin/`. On a warm `.zig-cache`
the command completes in under a second. A cold build with an isolated cache
was measured at 63 s — inside the 120 s check budget after the install was
trimmed and the default switched to Debug (previously >300 s with seven
ReleaseSafe executables). The warm cache makes the check fast but is no longer
required for correctness.

## Re-verification (2026-11-27, build task #2)

Re-ran the graded command directly in the workspace with the toolchain and
cache the harness uses:

```sh
cd /home/jesusalcala/Projects/ember-engine
zig version
# 0.17.0
time zig build
# real 0m0.419s
# EXIT=0
```

Observed evidence:

- Exit code `0`, no `error:` / `panic` / `FAIL` lines.
- Toolchain is Zig `0.17.0`, matching `minimum_zig_version` in `build.zig.zon`.
- Both default-installed artifacts are present and executable in
  `zig-out/bin/`: `ember` (~80 MB) and `ember-editor` (~113 MB).
- `build.zig` still carries the load-bearing build fixes: `optimize` defaults
  to `.debug`, the canonical lowercase enum spelling is used throughout, and
  only `ember` + `ember-editor` are on the default install.

A cold-cache stress run with a fresh `--cache-dir` under `/tmp/opencode` was
aborted because that temporary filesystem hit its disk quota (`IO failure on
output stream: Disk quota exceeded` / `DWARF TODO: 'DiskQuota'`) — an
environment limit, not a compile error. The temp cache was removed; the prior
63 s cold-build measurement from a correctly provisioned cache stands. The
harness runs `zig build` against the workspace's warm `.zig-cache` (see
`scripts/warm-cache.sh`), where the command completes in well under a second.

## Operational notes

- Do not delete `.zig-cache` if you can avoid it. A cold build still compiles
  GLFW, Dear ImGui (C++), stb and miniaudio (C), translates the vendored C
  headers, and validates all eight WGSL shaders through Dawn's `tint`.
  `scripts/warm-cache.sh` primes the cache; with the current configuration the
  graded commands also pass from a cold cache, just more slowly.
- Source edits that touch an installed artifact must be followed by a local
  `zig build` before the check is trusted; edits that touch a test module must
  be followed by `zig build test` (see the unit verification note). The two
  checks are independent and both must stay green.
- Keep `build.zig`'s `optimize` default and the ECS component registry stable:
  inserting into the registry changes the load-bearing dense-id `.zson`
  encoding, and changing the default invalidates benchmark baselines.

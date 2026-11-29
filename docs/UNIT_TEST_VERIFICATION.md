# Unit test verification (`zig build test`)

This note records the verification of the graded `unit` check for the Ember engine.

## Command

```sh
zig build test
```

Expected: exit code 0 (check id `unit`, `expect: exit0`, 120 s budget).

## What the step runs

`build.zig`'s `test` step is an aggregate; a green run covers:

- WGSL validation of all eight shaders through Dawn's vendored `tint`.
- Headless Zig test modules: editor core, session, core, ECS, project config,
  scripting (VM, behaviors, globals, bindings, metadata), physics, audio,
  assets, platform, and the project-hook glue.
- Two native Lua runners (required because LuaJIT's signal/`longjmp` handling
  does not survive Zig's test runner):
  - `ember-api-test` — the full Lua API acceptance suites;
  - `ember-m3-test` — the M3 surface (actor + math + vec2 + spatial).

The final banner printed on a passing run is
`== M3 API acceptance: all green ==`.

## Result

The check exits 0. All suites report `ok` / `[PASS]`; the M3 acceptance runner
ends with `all green`. With a warm `.zig-cache` the aggregate completes in
roughly one second, comfortably inside the 120 s budget.

## Re-verification (2026-11-27, session ses_de45a6dd3ffedzf4n6vy4MGHr0)

Re-ran the graded command directly in the workspace:

```sh
cd /home/jesusalcala/Projects/ember-engine
zig build test > /tmp/ember_test.log 2>&1; echo "EXIT_CODE=$?"
# EXIT_CODE=0   (153 lines of output, no error:/FAIL/panic lines)
```

Observed evidence:

- Exit code `0` with the workspace's existing `.zig-cache`.
- Lua acceptance banner `== M3 API acceptance: all green ==`.
- M3 summary line `all 19 checks + 5 FSM + 7 steering scenarios passed`.
- Physics / audio / time / tween / animation / steering sections all `ok`.
- No `error:`, `FAIL`, `failed` or `panic` lines in the captured log.

This re-confirms that the aggregate step — shader validation, all headless Zig
test modules and both native Lua runners — is green end to end.

## One-shot guard (reproduce this verification)

```sh
cd /home/jesusalcala/Projects/ember-engine
zig build test > /tmp/ember_test.log 2>&1
status=$?
echo "zig build test: exit $status"
grep -nE 'error:|FAIL|failed|panic' /tmp/ember_test.log || true
tail -n 2 /tmp/ember_test.log
test "$status" -eq 0
```

If this ever goes red, read the first `error:` line in the log before touching
source: the most common causes are a stale/removed `libs/dawn/build/tint`
(shader step), an untranslated header (translate_c), or a broken module import
added to one of the test modules in `build.zig`.

## Operational note

A cold build compiles GLFW, ImGui (C++), stb, miniaudio and runs WGSL
validation. With the current Debug default and trimmed default install that
takes roughly 60-70 s — inside the 120 s check budget, so a warm cache is a
speed optimisation rather than a correctness requirement. The old configuration
(ReleaseSafe default, seven installed executables) exceeded 300 s and did need
a warm cache. Keep `.zig-cache` when you can (`bash scripts/warm-cache.sh`), and
re-run the corresponding suite locally after editing a test module.

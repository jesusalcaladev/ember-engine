# Ember UI / Editor quality audit

Review artifact for the "Unreal-grade UI, VSCode-like editor" objective. This is
a **review document**, not engine documentation: `docs/` describes how the
engine works; this file records what the shipped surface currently delivers and
which gaps are safe to close next. Source of truth for what exists is the code
under `src/tools/editor/` and `src/engine/ui/`, plus `docs/EDITOR-SURFACE.md`.

## Graded status

| Check | Command | Result |
|---|---|---|
| unit | `zig build test` | exit 0 |
| build | `zig build` | exit 0 |

Both pass. The build-time fix (default `.debug`, dev tools off the default
install, cache warm-up helper) is recorded in `docs/BUILD_AUDIT.md`.

## What is already at professional quality

- **Docking shell** — `src/tools/editor/shell.zig`: ImGui docking, a single
  workspace tab bar, panels that can be detached and re-docked.
- **VSCode-like code pane** — `src/tools/editor/code_pane.zig`: tabs, folding,
  completion and Ctrl+Click help over the Lua surface.
- **Inspector** — `src/tools/editor/inspector.zig` driven by typed Lua setters;
  no stringly-typed `set_field` in the frame loop (see `docs/EDITOR-SURFACE.md`).
- **Viewport** — `src/tools/editor/viewport.zig`: region camera, ImGuizmo
  gizmo, picking, Play/Stop with a real bit-exact snapshot (`src/engine/session/`).
- **Component library** — `src/engine/ui/`: pure functions of props, state in
  `reactive.Store`; a single file owns literal colours (`theme.zig`), which is
  what makes a coherent re-theme possible.
- **Native dialogs without allocation in the frame loop** — Save-As modal and
  the Unity-style New Project dialog own fixed buffers and queue disk work.

## Fixed in this pass

- **Silent loss of unsaved work (was high impact).** Ctrl+N, Ctrl+O and Quit
  used to replace or discard the whole scene without asking. They now route
  through a fixed-buffer "Unsaved Changes" modal with *Save & Continue*,
  *Don't Save* and *Cancel*. The destructive command is held as an enum tag and
  dispatched on a later frame; *Save & Continue* waits for the queued write and
  refuses to replace the scene if it failed. Covered by a regression test in
  `src/tools/editor/editor_state.zig`.

## Open gaps, ordered by risk (low → high)

1. **Measured editor overlay cost.** `spec.md` caps the editor overlay at
   2 ms; the number has not been published. Add it to `PROFILING.md` using the
   existing profiler zones — measurement only, no behaviour change.
2. **Audit documentation consistency.** Every API named in `docs/` must exist
   in `src/engine/script/metadata.zig` (AGENT.md §1). A script that checks this
   would turn a manual rule into a CI gate.
3. **Group transform of multi-selection.** The gizmo handles one actor; group
   transforms need a pivot over the selection bounds and a delta applied to
   every selected actor. Contained in `viewport.zig` + `editor_state.zig`.
4. **Shape handles.** `physics.reshape` and `occluder.set_polygon` already have
   Lua bindings but no direct inspector handles; adding drag handles is a
   viewport/inspector change, not a new binding.
5. **File dialogs / paths.** Fixed-path modals exist; a native folder browser
   is a larger platform change and should come last.

## Input / chrome polish applied

- The top menu bar now uses the theme's horizontal padding and item spacing;
  vertical padding stays zero because ImGui derives the bar's height from the
  font and `FramePadding`, not from `WindowPadding`. Menu items share the
  frame rounding so a highlight in the top bar does not look square next to
  every other control.
- `input_map` bindings (including `JOY_*`) reach Lua in both runtime and Play
  mode. A press is consumed by one fixed step and re-asserted for the frame
  update, so multiple catch-up steps cannot fire it more than once.
- Text **on** an accent fill now has the same 4.5:1 gate as text next to one:
  `theme.zig` gained `ui theme: text on an accent fill clears 4.5:1 in every
  preset`, which caught the Unity preset's white-on-blue at 4.20:1. Its accent
  was darkened to `#3A76B4` (4.74:1) with `accent_soft` following it; semantic
  colours stayed identical in all four presets. See
  `docs/UI_ACCESSIBILITY_GATE.md`. `zig build test` remains green.

## Improvement guard

Any change to a hot path must be measured: `zig build bench` exits non-zero on
a >5 % regression (AGENT.md §3). The two graded checks must stay green after
every edit. Do not delete `.zig-cache`; warm it with `bash scripts/warm-cache.sh`.

# UI accessibility gate: text on accent fills

A chrome theme is not finished when its colours have names. Every label that
sits **on** an accent fill — a checkmark, a selected tab, an icon button — is
still body text and must clear WCAG 2.2's 4.5:1 contrast bar. This note records
the gate added to the headless UI suite and the token defect it caught.

## The invariant

`src/engine/ui/theme.zig` exposes pure `luminance`/`contrast` functions and the
test `ui theme: text on an accent fill clears 4.5:1 in every preset`. For every
preset it checks both `accent_text` and `text_on_accent` against the base
`accent` fill:

```zig
try testing.expect(contrast(c.accent_text, c.accent) >= 4.5);
try testing.expect(contrast(c.text_on_accent, c.accent) >= 4.5);
```

The test belongs in the headless half of the suite (`zig build test` → `test-ui`):
it is a decision about numbers, not a pixel, so it needs no GPU, no Dawn and no
display. A future "nicer blue" that fails the bar turns a graded check red
instead of quietly making the editor unreadable on a projector.

## What it caught

| Preset | Before | After | Result |
|---|---|---|---|
| Mono | #080808 on #EDEDED — 17.11:1 | unchanged | pass |
| Unity | #FFFFFF on #3F7FBF — **4.20:1** | #FFFFFF on #3A76B4 — **4.74:1** | pass |
| Ember | #1A0E04 on #FF8C2B — 8.15:1 | unchanged | pass |
| Ice | #03121A on #38C6F2 — 9.52:1 | unchanged | pass |

Unity's accent was darkened slightly (and `accent_soft`, a derived token,
followed it) so white accent text clears the gate. The hue and the preset's
identity are untouched; only the lightness changed. Semantic colours —
`success`, `warning`, `danger`, `play`, `stop` — remain identical in every
preset, so switching themes still cannot change what a signal means.

## Verification

```sh
cd /home/jesusalcala/Projects/ember-engine
zig build test > /tmp/ember-test.log 2>&1; echo "EXIT=$?"
```

Expected: `EXIT=0`, with the M3 banner `== M3 API acceptance: all green ==`.
The new test is picked up automatically: `src/engine/ui/test_root.zig` imports
`theme.zig`, and `build.zig` wires the UI suite into the aggregate `test` step
(and also exposes it as `zig build test-ui`).

The surface-token contrast gate for text **next to** a fill already existed
(`every text token clears 4.5:1 on its own surfaces`). This note closes the
other half of the problem: text **on** the fill.

#!/usr/bin/env bash
# ui-signoff.sh — side-by-side sheet: Unreal/Unity references vs Ember captures.
#
# Usage:
#   bash scripts/ui-signoff.sh /path/to/references /tmp/opencode
#
# The reference directory must contain ref1.png ... ref9.png. They are stored
# permanently in docs/reference/ui/ (the nine images supplied by the user).
# The second argument is where the editor wrote its captures (default
# /tmp/opencode). Output: <captures>/reference-signoff.png.
set -euo pipefail

refs="${1:-}"
captures="${2:-/tmp/opencode}"

if [ -z "$refs" ] || [ ! -d "$refs" ]; then
  echo "usage: $0 <reference-dir> [capture-dir]" >&2
  exit 2
fi

# Each reference is paired with the Ember capture exercising the same surface.
pairs=(
  "ref1.png:final-script.png"   # UE Blueprint graph -> Lua script workspace
  "ref2.png:final-scene.png"    # UE level editor -> scene + gizmo
  "ref3.png:final-scene.png"    # UE annotated layout -> scene chrome
  "ref4.png:final-game.png"     # Godot-like viewport -> Game workspace
  "ref5.png:final-scene.png"    # UE static mesh editor -> viewport + details
  "ref6.png:final-ui.png"       # UE Details panel -> Inspector
  "ref7.png:final-float.png"    # UE editor overview -> floating dock
  "ref8.png:final-debug.png"    # UE blueprint/debug -> Debug dock
  "ref9.png:final-ui.png"       # UE Outliner -> hierarchy + inspector
)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

i=0
for pair in "${pairs[@]}"; do
  ref="${pair%%:*}"
  cap="${pair##*:}"
  i=$((i + 1))
  if [ ! -f "$refs/$ref" ]; then
    echo "missing reference: $refs/$ref" >&2
    exit 3
  fi
  if [ ! -f "$captures/$cap" ]; then
    echo "missing capture: $captures/$cap (run the editor flags in docs/RMLUI-PLAN.md)" >&2
    exit 4
  fi
  magick "$refs/$ref" -resize '520x360>' "$tmp/ref-$i.png"
  magick "$captures/$cap" -resize '520x360>' "$tmp/ember-$i.png"
  magick montage "$tmp/ref-$i.png" "$tmp/ember-$i.png" \
    -tile 2x1 -geometry +6+6 -background '#0b0f16' \
    -set label "reference $i | ember $i" "$tmp/pair-$i.png"
done

magick montage "$tmp"/pair-*.png -tile 1x9 -geometry +4+4 \
  -background '#0b0f16' "$captures/reference-signoff.png"

echo "wrote $captures/reference-signoff.png"
identify "$captures/reference-signoff.png"

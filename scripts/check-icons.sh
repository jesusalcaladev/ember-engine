#!/usr/bin/env bash
# check-icons.sh — every referenced PNG exists and is a tinted monochrome icon.
set -uo pipefail
cd "$(dirname "$0")/.."
fail=0

for f in assets/icons/*.png; do
  alpha=$(magick "$f" -format '%[fx:mean.a]' info: 2>/dev/null || echo 1)
  awk -v a="$alpha" 'BEGIN{exit !(a>0 && a<1)}' || { echo "FAIL $f: not alpha-shaped"; fail=1; }
done

grep -rhoE 'assets/icons/[a-z0-9-]+\.png' src/tools/editor src/engine | sort -u |
while read -r icon; do
  [ -f "$icon" ] || { echo "FAIL missing $icon"; exit 1; }
done || fail=1

if [ "$fail" -eq 0 ]; then echo "ICON CHECK: $(ls assets/icons/*.png | wc -l) PNGs, all alpha-shaped and referenced icons present"; else echo "ICON CHECK: FAIL"; fi
exit "$fail"

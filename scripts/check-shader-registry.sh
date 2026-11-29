#!/usr/bin/env bash
# Guard: every WGSL shader on disk must be registered in build.zig's tint list.
#
# build.zig validates shaders by an explicit list of paths. A new .wgsl file
# that is not added to that list is *silently absent* from validation, and a
# shader that only fails at runtime is a blank screen with no explanation.
# This script turns that hand-maintained rule into a checkable one.
set -euo pipefail

cd "$(dirname "$0")/.."

shader_dir="src/engine/render/shaders"
registered="$(mktemp)"
on_disk="$(mktemp)"
trap 'rm -f "$registered" "$on_disk"' EXIT

grep -oE '"src/engine/render/shaders/[^"]+\.wgsl"' build.zig \
    | tr -d '"' | sort -u > "$registered"
find "$shader_dir" -maxdepth 1 -type f -name '*.wgsl' -printf '%p\n' \
    | sort -u > "$on_disk"

unregistered="$(comm -23 "$on_disk" "$registered")"
stale="$(comm -13 "$on_disk" "$registered")"

status=0
if [ -n "$unregistered" ]; then
    echo "ERROR: WGSL shaders present on disk but NOT validated by build.zig:"
    echo "$unregistered" | sed 's/^/  /'
    status=1
fi
if [ -n "$stale" ]; then
    echo "ERROR: shaders registered in build.zig but missing on disk:"
    echo "$stale" | sed 's/^/  /'
    status=1
fi

if [ "$status" -eq 0 ]; then
    echo "OK: $(wc -l < "$on_disk") WGSL shaders, all registered for tint validation."
fi
exit "$status"

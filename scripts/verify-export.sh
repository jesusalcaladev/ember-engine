#!/usr/bin/env bash
# Export verification: builds the Linux bundle, runs it OUTSIDE the project
# tree (only the binary, the .pak and the config plus the shared libraries the
# binary needs), and proves the runtime serves assets from the pak only.
#
#   ./scripts/verify-export.sh
#
# Exit 0 = the export runs isolated and a missing pak entry is an error, never
# a read from the project tree.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
OUT="${TMPDIR:-/tmp}/opencode/ember-export-verify"

echo "==> building the export"
zig build export
zig build pak

echo "==> assembling the bundle in $OUT"
rm -rf "$OUT"
mkdir -p "$OUT/lib"
cp zig-out/dist/ember zig-out/dist/game.pak zig-out/dist/project.config "$OUT/"

# The runtime links Dawn as shared libraries today. Copy every non-system
# library beside the binary (a single static binary is the remaining step),
# resolving the repo-relative rpath entries against the project root.
ldd zig-out/dist/ember | awk '{print $3}' | grep '\.so' | while read -r lib; do
    case "$lib" in
        /usr/*) continue ;;
        /*) cp "$lib" "$OUT/lib/" ;;
        *) cp "$ROOT/$lib" "$OUT/lib/" ;;
    esac
done

echo "==> running isolated (pak-only, scene from the archive)"
(
    cd "$OUT"
    LD_LIBRARY_PATH=lib ./ember --headless --frames 2 --scene samples/scene.zson 2>&1
) | tee "$OUT/run.log"
grep -q "mounted game.pak (pak-only)" "$OUT/run.log"
grep -q "scene 'samples/scene.zson': 28 entities" "$OUT/run.log"
# RmlUI's own file interface is the VFS too: the fonts are in the pak and there
# is no libs/ tree beside the bundle.
grep -q "Loaded font face 'Inter'" "$OUT/run.log"

echo "==> running from the project tree with the pak (no filesystem fallback)"
./zig-out/dist/ember --headless --frames 1 --pak zig-out/dist/game.pak \
    --scene samples/first-game/game.zson 2>&1 | tee "$OUT/negative.log"
# The scene EXISTS on disk; only the pak-only VFS explains the miss.
test -f samples/first-game/game.zson
grep -q "scene 'samples/first-game/game.zson': FileNotFound" "$OUT/negative.log"

echo "EXPORT VERIFY: OK"

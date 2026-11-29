#!/usr/bin/env bash
# Guard: meta/ember.lua must be generated from src/engine/script/metadata.zig.
#
# AGENT.md §3 forbids editing the stubs by hand: the metadata is the single
# source of truth for bindings, registry and generated stubs. A drift means a
# binding was added or renamed without regenerating, so the editor's typed
# surface and the docs disagree with what the engine actually exposes.
set -euo pipefail

cd "$(dirname "$0")/.."

stub="meta/ember.lua"
backup="$(mktemp)"
generated="$(mktemp)"
trap 'cp "$backup" "$stub" 2>/dev/null || true; rm -f "$backup" "$generated"' EXIT

cp "$stub" "$backup"

# The stub tool owns its output path; regenerate into the working tree, compare,
# then restore in the trap so this guard never leaves a modified file behind.
zig build stubs >/dev/null
cp "$stub" "$generated"

if ! cmp -s "$backup" "$generated"; then
    echo "ERROR: meta/ember.lua is out of sync with metadata.zig."
    echo "Run 'zig build stubs' and commit the regenerated file."
    diff -u "$backup" "$generated" | head -40 || true
    exit 1
fi

echo "OK: meta/ember.lua matches metadata.zig ($(wc -l < "$generated") lines)."

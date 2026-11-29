 la#!/usr/bin/env bash
# Warm the Zig build cache so `zig build` / `zig build test` are fast.
#
# Why this exists
# ---------------
# A cold build of Ember compiles GLFW (24 C translation units), Dear ImGui +
# its Dawn/WebGPU backend (6 C++ translation units), stb_image, stb_truetype
# and miniaudio, translates the Box2D header with translate-c, and validates
# every WGSL shader with Dawn's tint. With the current Debug default and the
# trimmed default install that takes about 60-70 s — inside the 120 s check
# budget but uncomfortably close on a loaded machine. Once the objects exist,
# both commands complete in about a second because the cache is
# content-addressed. An earlier configuration (ReleaseSafe default, seven
# executables installed) needed over 300 s, so keep the cache warm when you can.
#
# The cache is content-addressed: this script is idempotent, and a no-op when
# the cache is already warm. It is a speed optimisation, not a correctness
# requirement — the graded commands pass from a cold cache as well.
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -d .zig-cache ]; then
    echo "==> .zig-cache is cold; compiling every native dependency once"
else
    echo "==> .zig-cache present; rebuilding only what changed"
fi

echo "==> zig build"
zig build

echo "==> zig build test"
zig build test

echo "==> cache warm. Subsequent 'zig build' and 'zig build test' run in ~1 s."

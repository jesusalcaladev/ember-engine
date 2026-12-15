#!/usr/bin/env bash
# libs/bootstrap.sh — Fetches and builds the engine's native dependencies (M0).
#
# Usage:  bash libs/bootstrap.sh
#
# - cmake/ninja: local binaries in .tools/ (never touches the system)
# - GLFW: shallow clone of release 3.4
# - Sokol: shallow clone of the commit pinned in libs/sokol.commit
#   (single headers, no build step — the graphics backend)
#
# Idempotent: re-running does not re-download what is already present.
# libs/sokol.commit is the single source of truth for the Sokol version.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS="$ROOT/.tools"
LIBS="$ROOT/libs"
mkdir -p "$TOOLS" "$LIBS"

echo "==> Local tools in $TOOLS"
export PATH="$TOOLS/cmake/bin:$TOOLS:$PATH"

# --- cmake (official binary) ------------------------------------------------
if [ ! -x "$TOOLS/cmake/bin/cmake" ]; then
  echo "==> Downloading cmake"
  tag="$(curl -fsSL https://api.github.com/repos/Kitware/CMake/releases/latest \
        | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)"
  curl -fsSL -o "$TOOLS/cmake.tar.gz" \
    "https://github.com/Kitware/CMake/releases/download/v${tag}/cmake-${tag}-linux-x86_64.tar.gz"
  tar -xzf "$TOOLS/cmake.tar.gz" -C "$TOOLS"
  mv "$TOOLS/cmake-${tag}-linux-x86_64" "$TOOLS/cmake"
  rm -f "$TOOLS/cmake.tar.gz"
fi

# --- ninja (official binary) ------------------------------------------------
if [ ! -x "$TOOLS/ninja" ]; then
  echo "==> Downloading ninja"
  curl -fsSL -o "$TOOLS/ninja.zip" \
    https://github.com/ninja-build/ninja/releases/latest/download/ninja-linux.zip
  python3 -m zipfile -e "$TOOLS/ninja.zip" "$TOOLS"
  # python zipfile does not preserve the executable bit
  chmod +x "$TOOLS/ninja"
  rm -f "$TOOLS/ninja.zip"
fi

# --- GLFW 3.4 ----------------------------------------------------------------
if [ ! -d "$LIBS/glfw/.git" ]; then
  echo "==> Cloning GLFW 3.4"
  git clone --depth 1 --branch 3.4 https://github.com/glfw/glfw "$LIBS/glfw"
fi
echo "glfw commit: $(git -C "$LIBS/glfw" rev-parse HEAD)"

# --- Box2D v3 (M4 physics) ---------------------------------------------------
# Pinned by TAG in libs/box2d.commit, unlike Sokol (pinned by commit): Box2D
# publishes tags, and a release tag is a far more stable thing to pin than a
# SHA on a moving branch.
B2PIN="$(tr -d '[:space:]' < "$LIBS/box2d.commit")"
if [ ! -d "$LIBS/box2d/.git" ]; then
  echo "==> Cloning Box2D @ $B2PIN"
  git clone --depth 1 --branch "$B2PIN" https://github.com/erincatto/box2d "$LIBS/box2d"
elif [ "$(git -C "$LIBS/box2d" describe --tags --exact-match 2>/dev/null || true)" != "$B2PIN" ]; then
  echo "==> Checking out Box2D $B2PIN"
  git -C "$LIBS/box2d" fetch -q --depth 1 origin "refs/tags/$B2PIN:refs/tags/$B2PIN"
  git -C "$LIBS/box2d" checkout -q --detach "refs/tags/$B2PIN"
fi
echo "box2d tag: $(git -C "$LIBS/box2d" describe --tags 2>/dev/null || echo "$B2PIN")"

# --- Editor typefaces (Inter + JetBrains Mono) ------------------------------
# ImGui's built-in font is ProggyClean: 13px bitmap, drawn at any DPI it looks
# like a DOS screenshot. Every screenshot of an editor built with it looks
# amateur, which is the one impression a tool must not make. So the two faces
# below are downloaded and the editor builds its atlas from them.
#
# Pinned in libs/fonts.commit, parsed here: one `release <ver> <url>` per block
# followed by the `files <in-archive> <out-name>` pairs to keep. Idempotent —
# a face already present is not re-downloaded.
echo "==> Typefaces (Inter + JetBrains Mono)"
mkdir -p "$LIBS/fonts"
FONTS_TMP="$TOOLS/fonts-tmp"
mkdir -p "$FONTS_TMP"
# One awk-driven pass would be shorter; this is a shell loop over a 20-line
# file, and the failure mode of the clever version (a silently skipped block)
# is a missing glyph that nobody notices until a screenshot.
release_url=""
while read -r kind a b rest; do
  case "$kind" in
    ''|\#*) continue ;;
    release)
      release_url="$b"
      archive="$FONTS_TMP/$(basename "$b")"
      if [ ! -f "$archive" ]; then
        echo "    downloading $(basename "$b")"
        curl -fsSL -o "$archive" "$b"
      fi
      ;;
    files)
      dest="$LIBS/fonts/$b"
      if [ ! -f "$dest" ]; then
        python3 - "$archive" "$a" "$dest" <<'PY'
import sys, zipfile
archive, member, dest = sys.argv[1], sys.argv[2], sys.argv[3]
with zipfile.ZipFile(archive) as z, z.open(member) as src, open(dest, "wb") as out:
    out.write(src.read())
PY
        echo "    $(basename "$b")"
      fi
      ;;
  esac
done < <(sed -e 's/#.*//' "$LIBS/fonts.commit" | sed -e '/^$/d')
echo "fonts: $(ls "$LIBS/fonts" 2>/dev/null | tr '\n' ' ')"

# Box2D compiles with `-Werror` on its own target (src/CMakeLists.txt), which
# lands AFTER CMAKE_C_FLAGS and so cannot be overridden from the command line.
# GCC's strict-aliasing and maybe-uninitialized analyses fire false positives on
# its `offsetof(b2Vec2, ...)` field reads, so the build fails on a modern GCC.
# Relaxing it here — idempotently, re-applied on every run, never committed —
# is cheaper than patching a vendored dependency at every call site. It does not
# modify any Box2D source file, only its build flags.
if [ -f "$LIBS/box2d/src/CMakeLists.txt" ] && grep -q -- "-Werror" "$LIBS/box2d/src/CMakeLists.txt"; then
  echo "==> Relaxing Box2D -Werror (GCC false positives on offsetof)"
  sed -i 's/-Werror//g' "$LIBS/box2d/src/CMakeLists.txt"
fi
# The target also sets the CMake 3.24+ property `COMPILE_WARNING_AS_ERROR ON`,
# which expands to per-diagnostic `-Werror=<name>` flags — that is the one
# actually failing here, so the property has to go too.
if [ -f "$LIBS/box2d/src/CMakeLists.txt" ] && grep -q "COMPILE_WARNING_AS_ERROR" "$LIBS/box2d/src/CMakeLists.txt"; then
  sed -i 's/COMPILE_WARNING_AS_ERROR ON/COMPILE_WARNING_AS_ERROR OFF/' "$LIBS/box2d/src/CMakeLists.txt"
fi

if [ ! -d "$LIBS/box2d/install/lib" ]; then
  echo "==> Building Box2D v3 (Release)"
  # Box2D ships `-Werror`, and its `b2Vec2` fields are read through
  # `offsetof` in a way GCC's strict-aliasing analysis flags (false positive:
  # the accesses are to the same object). Downgrading to warnings keeps the
  # build working on a modern GCC without patching the dependency — we do not
  # modify vendored sources.
  cmake -S "$LIBS/box2d" -B "$LIBS/box2d/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$LIBS/box2d/install" \
    -DBOX2D_SAMPLES=OFF -DBOX2D_UNIT_TESTS=OFF -DBOX2D_BENCHMARKS=OFF
  cmake --build "$LIBS/box2d/build" --target install
fi
echo "box2d installed: $(ls "$LIBS/box2d/install/lib" 2>/dev/null | tr '\n' ' ')"

# --- RmlUI + FreeType (M14R+: the single UI toolkit) -----------------------
# Pinned by commit in libs/rmlui.commit + libs/freetype.commit, like Sokol.
# RmlUI MUST be built with Zig's C++ compiler and LuaJIT's headers first on the
# include path: -isystem puts /usr/include/lua.h (5.5) ahead of LuaJIT and the
# bindings then reference Lua 5.2+ symbols LuaJIT does not have.
RMLPIN="$(tr -d '[:space:]' < "$LIBS/rmlui.commit")"
FTPIN="$(tr -d '[:space:]' < "$LIBS/freetype.commit")"
SOKPIN="$(tr -d '[:space:]' < "$LIBS/sokol.commit")"
for entry in "rmlui https://github.com/mikke89/RmlUi $RMLPIN" \
             "freetype https://github.com/freetype/freetype $FTPIN" \
             "sokol https://github.com/floooh/sokol $SOKPIN"; do
  set -- $entry
  name="$1"; url="$2"; pin="$3"
  if [ ! -d "$LIBS/$name/.git" ]; then
    echo "==> Cloning $name @ $pin"
    git init -q "$LIBS/$name"
    git -C "$LIBS/$name" remote add origin "$url"
    git -C "$LIBS/$name" fetch -q --depth 1 origin "$pin"
    git -C "$LIBS/$name" checkout -q --detach FETCH_HEAD
  fi
  echo "$name commit: $(git -C "$LIBS/$name" rev-parse HEAD)"
done

# Minimal FreeType: no PNG/Brotli/BZip2/Zlib dependencies.
if [ ! -f "$LIBS/freetype/install/lib/libfreetype.a" ]; then
  echo "==> Building FreeType (minimal, static)"
  cmake -S "$LIBS/freetype" -B "$LIBS/freetype/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$LIBS/freetype/install" \
    -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_PNG=ON -DFT_DISABLE_BROTLI=ON \
    -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_ZLIB=ON
  cmake --build "$LIBS/freetype/build" --target install
fi

# Zig wrappers: LuaJIT headers must win over /usr/include/lua.h.
cat > "$TOOLS/zig-cxx" <<'SH'
#!/bin/sh
exec /usr/bin/zig c++ -I/usr/include/luajit-2.1 "$@"
SH
cat > "$TOOLS/zig-cc" <<'SH'
#!/bin/sh
exec /usr/bin/zig cc "$@"
SH
chmod +x "$TOOLS/zig-cxx" "$TOOLS/zig-cc"

if [ ! -f "$LIBS/rmlui/install/lib/librmlui_lua.a" ]; then
  echo "==> Building RmlUI + RmlLua (static, Zig C++/libc++)"
  cmake -S "$LIBS/rmlui" -B "$LIBS/rmlui/build" -G Ninja \
    -DCMAKE_C_COMPILER="$TOOLS/zig-cc" \
    -DCMAKE_CXX_COMPILER="$TOOLS/zig-cxx" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$LIBS/rmlui/install" \
    -DBUILD_SHARED_LIBS=OFF -DRMLUI_LUA_BINDINGS=ON \
    -DRMLUI_LUA_BINDINGS_LIBRARY=luajit \
    -DRMLUI_LOTTIE_PLUGIN=OFF -DRMLUI_SVG_PLUGIN=OFF \
    -DBUILD_TESTING=OFF -DRMLUI_SAMPLES=OFF \
    -DCMAKE_PREFIX_PATH="$LIBS/freetype/install" \
    -DFREETYPE_LIBRARY="$LIBS/freetype/install/lib/libfreetype.a" \
    -DFREETYPE_INCLUDE_DIRS="$LIBS/freetype/install/include/freetype2" \
    -DLUAJIT_LIBRARY=/usr/lib/libluajit-5.1.so \
    -DLUAJIT_INCLUDE_DIR=/usr/include/luajit-2.1
  cmake --build "$LIBS/rmlui/build" --target install
fi
echo "rmlui: $(ls "$LIBS/rmlui/install/lib" 2>/dev/null | tr '\n' ' ')"

echo "==> Bootstrap complete"

# --- Windows cross deps (--windows): LuaJIT + FreeType + RmlUI for mingw ---
# Builds the D3D11 variant's native libraries into libs/winbuild/ with zig cc
# as the cross compiler (no mingw-gcc needed). Idempotent like the rest.
# Usage: bash libs/bootstrap.sh --windows   (after a plain bootstrap run)
if [[ "${1:-}" == "--windows" ]]; then
  echo "==> Windows cross deps (zig cc -target x86_64-windows-gnu)"
  WIN="$LIBS/winbuild"
  mkdir -p "$WIN" "$TOOLS/wincc"
  cat > "$TOOLS/wincc/cc.sh" <<'SH'
#!/bin/sh
exec zig cc -target x86_64-windows-gnu "$@"
SH
  cat > "$TOOLS/wincc/hostcc.sh" <<'SH'
#!/bin/sh
exec zig cc "$@"
SH
  cat > "$TOOLS/wincc/cxx.sh" <<'SH'
#!/bin/sh
exec zig c++ -target x86_64-windows-gnu "$@"
SH
  cat > "$TOOLS/wincc/windres.sh" <<'SH'
#!/bin/sh
# windres substitute: FreeType's ftver.rc is version info only.
out=""
for a in "$@"; do out="$a"; done
printf 'int ember_empty_rc_anchor;\n' > "$TOOLS/wincc/empty_rc.c"
exec zig cc -target x86_64-windows-gnu -c "$TOOLS/wincc/empty_rc.c" -o "$out"
SH
  chmod +x "$TOOLS/wincc/"*.sh

  # LuaJIT (pinned commit; the makefile wants TARGET_LJARCH, and wrapper
  # scripts because multi-word CC breaks its rules).
  LUAFIX=b82d612fe6d4d9901e63cb9fb9d7ddd201b03180
  if [ ! -f "$WIN/luajit/LuaJIT/src/libluajit-5.1.dll.a" ]; then
    echo "==> LuaJIT (Windows)"
    rm -rf "$WIN/luajit/LuaJIT"
    mkdir -p "$WIN/luajit"
    git init -q "$WIN/luajit/LuaJIT"
    git -C "$WIN/luajit/LuaJIT" remote add origin https://github.com/LuaJIT/LuaJIT.git
    git -C "$WIN/luajit/LuaJIT" fetch -q --depth 1 origin "$LUAFIX"
    git -C "$WIN/luajit/LuaJIT" checkout -q --detach FETCH_HEAD
    make -C "$WIN/luajit/LuaJIT/src" -j2 \
      HOST_CC="$TOOLS/wincc/hostcc.sh" CC="$TOOLS/wincc/cc.sh" \
      TARGET_SYS=Windows TARGET_LJARCH=x64
    # zig cc links lib<name>.a; LuaJIT emits the .dll.a import lib name.
    ln -sf libluajit-5.1.dll.a "$WIN/luajit/LuaJIT/src/libluajit-5.1.a"
  fi

  # FreeType (minimal static, same feature set as the Linux build).
  if [ ! -f "$WIN/freetype/build/libfreetype.a" ]; then
    echo "==> FreeType (Windows)"
    cmake -S "$LIBS/freetype" -B "$WIN/freetype/build" -G Ninja \
      -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
      -DCMAKE_C_COMPILER="$TOOLS/wincc/cc.sh" \
      -DCMAKE_RC_COMPILER="$TOOLS/wincc/windres.sh" \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DFT_DISABLE_PNG=ON -DFT_DISABLE_BROTLI=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_ZLIB=ON
    cmake --build "$WIN/freetype/build" -j2
  fi

  # RmlUI + RmlLua against the Windows LuaJIT/FreeType above.
  if [ ! -f "$WIN/rmlui/build/librmlui_lua.a" ]; then
    echo "==> RmlUI (Windows)"
    cmake -S "$LIBS/rmlui" -B "$WIN/rmlui/build" -G Ninja \
      -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
      -DCMAKE_C_COMPILER="$TOOLS/wincc/cc.sh" -DCMAKE_CXX_COMPILER="$TOOLS/wincc/cxx.sh" \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DRMLUI_LUA_BINDINGS=ON -DRMLUI_LUA_BINDINGS_LIBRARY=luajit \
      -DRMLUI_LOTTIE_PLUGIN=OFF -DRMLUI_SVG_PLUGIN=OFF \
      -DBUILD_TESTING=OFF -DRMLUI_SAMPLES=OFF \
      -DFREETYPE_LIBRARY="$WIN/freetype/build/libfreetype.a" \
      -DFREETYPE_INCLUDE_DIRS="$WIN/freetype/build/include;$LIBS/freetype/include" \
      -DLUAJIT_LIBRARY="$WIN/luajit/LuaJIT/src/libluajit-5.1.dll.a" \
      -DLUAJIT_INCLUDE_DIR="$WIN/luajit/LuaJIT/src"
    cmake --build "$WIN/rmlui/build" -j2
  fi
  echo "==> Windows deps ready in $WIN"
fi

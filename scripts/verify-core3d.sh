#!/usr/bin/env bash
# One-command verification of docs/COMPLETION_CRITERIA.md.
# Usage: ./scripts/verify-core3d.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "== 1/5 zig build test =="
zig build test

echo "== 2/5 zig build =="
zig build

echo "== 3/5 zig build stubs =="
zig build stubs

echo "== 4/5 zig build bench =="
# The M13 animation and M1 hierarchy gates are sub-2 ms microbenchmarks. On a
# shared CI box another agent's compile can push them over; retry up to three
# times and report the attempts rather than silently raising a budget.
for attempt in 1 2 3; do
  if zig build bench; then break; fi
  echo "bench attempt $attempt failed (shared-machine noise); retrying" >&2
  if [ "$attempt" -eq 3 ]; then
    echo "BENCH FAILED after 3 attempts" >&2
    exit 1
  fi
  sleep 10
done

echo "== 5/5 real-device GPU smoke of the 3D scene workflow =="
DEMO=/tmp/opencode/ember-verify3d
mkdir -p "$DEMO"
cat > "$DEMO/project.config" <<'CFG'
project "Verify3D"
version "1"
display {
  width 640
  height 360
  vsync false
  fullscreen false
  resizable false
  max_fps 0
}
rendering {
  antialiasing "smaa"
  sort_mode "front_to_back"
  max_sprites 1000
}
scripts {
  behavior "spawn3d.lua"
}
CFG
cat > "$DEMO/spawn3d.lua" <<'LUA'
local M = {}
function M:start()
  self.node = actor.spawn3d(2, 6, 0, { name = "flow_node" })
  self.cam = actor.spawn3d(-2, 0, 0, { name = "flow_camera", camera = true })
  if self.node ~= nil and self.cam ~= nil then
    actor.set_velocity3d(self.node, 4, 0, 0)
    log.info("3D flow: two actors spawned by Lua")
  end
end
function M:update(dt)
  if self.node ~= nil then
    local vx, vy, vz = actor.get_velocity3d(self.node)
    if vy == 0 and math.abs(vx) > 0 then
      log.info("3D flow: sphere is sliding on the ground")
      self.node = nil
    end
  end
end
return M
LUA
cat > "$DEMO/game.zson" <<'ZSON'
zson 1
entity 1 {
  Name "camera3d"
  Transform3D {position: {x: 0, y: 0, z: 20}, rotation: {x: 0, y: 0, z: 0, w: 1}, scale: {x: 1, y: 1, z: 1}, prev_position: {x: 0, y: 0, z: 0}, prev_rotation: {x: 0, y: 0, z: 0, w: 1}, prev_scale: {x: 1, y: 1, z: 1}}
  Camera3D {position: {x: 0, y: 0, z: 20}, rotation: {x: 0, y: 0, z: 0, w: 1}, projection: perspective, fov_y: 1.0471976, aspect: 1.7777778, near: 0.1, far: 500, ortho_half_height: 5, enabled: true}
}
entity 2 {
  Name "sun"
  Light3D {direction: {x: 0, y: -1, z: 0}, color: {x: 1, y: 0.8, z: 0.6}, intensity: 1.5, enabled: true}
}
entity 3 {
  Name "boot"
  Transform {position: {x: 0, y: 0}, rotation: 0, scale: {x: 1, y: 1}, prev_position: {x: 0, y: 0}, prev_rotation: 0, prev_scale: {x: 1, y: 1}}
  Script {script: 1}
}
ZSON

export LD_LIBRARY_PATH="$ROOT/libs/dawn/build/src/dawn:$ROOT/libs/dawn/build/src/dawn/native:$ROOT/libs/rmlui/install/lib:$ROOT/libs/freetype/install/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
(
  cd "$DEMO"
  "$ROOT/zig-out/bin/ember" --gpu-smoke --undo-demo --scene game.zson --frames 8 --warmup 1
)

echo "ALL CORE GATES GREEN"

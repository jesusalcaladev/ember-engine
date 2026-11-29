#!/usr/bin/env bash
# ui-audit.sh — cheap, repeatable UI gate.
# Verifies references exist, builds are green, RCSS parses, icons resolve,
# the action probe mutates state, and the reference sign-off sheet exists.
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
ok()   { printf 'PASS  %s\n' "$1"; }
bad()  { printf 'FAIL  %s\n' "$1"; fail=1; }

for i in 1 2 3 4 5 6 7 8 9; do
  [ -f "docs/reference/ui/ref$i.png" ] || bad "reference ref$i.png missing"
done
[ -f /tmp/opencode/reference-signoff.png ] || bad "reference-signoff.png missing"

for cmd in "zig build" "zig build test" "zig build stubs"; do
  if $cmd >/dev/null 2>&1; then ok "$cmd"; else bad "$cmd"; fi
done
if zig build test-rmlui-ui 2>&1 | grep -q 'all checks passed'; then
  ok "zig build test-rmlui-ui"
else
  bad "zig build test-rmlui-ui"
fi

log=/tmp/opencode/ui-audit.log
timeout 120 ./zig-out/bin/ember-editor --frames 8 --select 0 \
  --capture /tmp/opencode/ui-audit.ppm > "$log" 2>&1 || bad "editor smoke run"
if bash scripts/check-icons.sh >/dev/null 2>&1; then ok "icon catalogue"; else bad "icon catalogue"; fi
if grep -q 'icon not found' "$log"; then bad "unresolved PNG icons"; else ok "PNG icons resolve"; fi
if grep -qi 'Syntax error' "$log"; then bad "RCSS parse error"; else ok "RCSS parses"; fi

platform_log=/tmp/opencode/ui-platform-pointer.log
timeout 180 ./zig-out/bin/ember-editor --frames 12 --select 0 \
  --demo-platform-pointer > "$platform_log" 2>&1 || bad "platform pointer run"
if grep -q 'PLATFORM POINTER AUDIT: 6/6' "$platform_log" && \
   grep -q 'logical .* -> input' "$platform_log"; then
  ok "$(grep 'PLATFORM POINTER AUDIT:' "$platform_log" | tail -1)"
else
  bad "platform pointer audit failed"
fi

click_log=/tmp/opencode/ui-click-audit.log
LDP="libs/dawn/build/src/dawn:libs/dawn/build/src/dawn/native:libs/rmlui/install/lib:libs/freetype/install/lib"
LD_LIBRARY_PATH="$LDP" timeout 180 ./zig-out/bin/ember-editor --frames 12 --select 0 \
  --demo-click-audit --detach-window > "$click_log" 2>&1 || bad "real click audit run"
if grep -q 'CLICK AUDIT TOTAL:' "$click_log" && \
   grep -q 'DETACHED CLICK AUDIT:' "$click_log" && \
   ! grep -q 'CLICK AUDIT FAIL\|DETACHED CLICK FAIL' "$click_log"; then
  ok "$(grep 'CLICK AUDIT TOTAL:' "$click_log" | tail -1)"
  ok "$(grep 'DETACHED CLICK AUDIT:' "$click_log" | tail -1)"
else
  bad "real click audit: $(grep 'FAIL' "$click_log" | head -3)"
fi

probe=$(timeout 120 ./zig-out/bin/ember-editor --frames 8 --ui-probe-all 2>&1 \
  | grep -a '^ACTION' | awk '{if($3=="MUTATED")c++;else n++} END{print c+0, n+0}')
set -- $probe
if [ "$1" -ge 101 ] && [ "$2" -eq 0 ]; then
  ok "action probe: $1 mutated / $2 no-change"
else
  bad "action probe: $1 mutated / $2 no-change"
fi

if [ "$fail" -eq 0 ]; then echo "UI AUDIT: PASS"; else echo "UI AUDIT: FAIL"; fi
exit "$fail"

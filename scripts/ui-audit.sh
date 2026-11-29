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
if grep -q 'icon not found' "$log"; then bad "unresolved PNG icons"; else ok "PNG icons resolve"; fi
if grep -qi 'Syntax error' "$log"; then bad "RCSS parse error"; else ok "RCSS parses"; fi

probe=$(timeout 120 ./zig-out/bin/ember-editor --frames 8 --ui-probe-all 2>&1 \
  | grep -a '^ACTION' | awk '{if($3=="MUTATED")c++;else n++} END{print c+0, n+0}')
set -- $probe
if [ "$1" -ge 94 ] && [ "$2" -eq 0 ]; then
  ok "action probe: $1 mutated / $2 no-change"
else
  bad "action probe: $1 mutated / $2 no-change"
fi

if [ "$fail" -eq 0 ]; then echo "UI AUDIT: PASS"; else echo "UI AUDIT: FAIL"; fi
exit "$fail"

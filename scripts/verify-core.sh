#!/usr/bin/env bash
# One-command verification of docs/COMPLETION_CRITERIA.md.
# Usage: ./scripts/verify-core.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "== 1/4 zig build test =="
zig build test

echo "== 2/4 zig build =="
zig build

echo "== 3/4 zig build stubs =="
zig build stubs

echo "== 4/4 zig build bench =="
# Sub-2 ms microbenchmarks can be pushed over by another agent's compile on a
# shared box; retry without relaxing any budget.
for attempt in 1 2 3; do
  if zig build bench; then break; fi
  echo "bench attempt $attempt failed (shared-machine noise); retrying" >&2
  if [ "$attempt" -eq 3 ]; then
    echo "BENCH FAILED after 3 attempts" >&2
    exit 1
  fi
  sleep 10
done

echo "ALL CORE GATES GREEN"

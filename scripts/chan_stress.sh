#!/usr/bin/env bash
# JOG-002.58: cross-worker channel/join stress. ROUNDS x timeout-bounded runs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JOG="${JOG_STRESS:-$ROOT/zig-out/bin/jog}"
OUT="$ROOT/out"
TIMEOUT_SECS="${TIMEOUT_SECS:-30}"
ROUNDS="${ROUNDS:-10}"
mkdir -p "$OUT"
(cd "$ROOT" && "$JOG" build examples/coro_chan_stress.jog -o out/chan_stress)
(cd "$ROOT" && "$JOG" build --race examples/coro_chan_stress.jog -o out/chan_stress_race)
fail=0
for variant in chan_stress chan_stress_race; do
  for i in $(seq 1 "$ROUNDS"); do
    if out="$(timeout "${TIMEOUT_SECS}s" "$OUT/$variant" 2>&1)" && echo "$out" | tail -n1 | grep -q '^ok$'; then
      :
    else
      echo "FAIL $variant round $i"; echo "$out"; fail=$((fail + 1))
    fi
  done
done
echo "chan_stress: $fail failure(s) over $((ROUNDS * 2)) runs"
(( fail == 0 )) || exit 1
echo OK

#!/usr/bin/env bash
# Build+run gate over the canonical README example set (JOG-002.01 CI).
# Every entry must build AND run cleanly on linux x64 — running catches
# lowering/runtime regressions unit tests miss (e.g. JOG-002.10 native
# spawn/jog_host_run_loop SIGSEGV).
# Runnable locally from the repo root: bash scripts/examples_smoke.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Always use the tree's freshly built jog — ignore an ambient stale $JOG
# (installed-bin trap; same policy as coro_stress.sh's JOG_STRESS override).
JOG="${JOG_SMOKE:-$ROOT/zig-out/bin/jog}"
OUT="$ROOT/out/examples_smoke"
mkdir -p "$OUT"

# Keep in sync with the README "Examples" smoke set + regression extras.
# Add new regressible examples here; skip those needing stdin/args/display.
examples=(
  hello.jog
  arith.jog
  extern_puts.jog
  structs.jog
  null_flow.jog
  cast_narrow.jog
  context_iface.jog
  subset.jog
  coro_yield.jog
  coro_pool.jog
  coro_with_dispatcher.jog
  coro_io_dispatcher.jog
  coro_task_join.jog
  coro_chan.jog
  coro_chan_for.jog
  coro_chan_stress.jog
  spawn.jog
  while_ops.jog
  for_continue.jog
  bitwise_ops.jog
  arrays.jog
  globals.jog
  float_extern.jog
  host_run_loop.jog
  std_math_smoke.jog
  object_flags.jog
  struct_global.jog
  ptr_method_mutate.jog
  if_expr.jog
  defer_break_cont.jog
  defer_enum.jog
  error_opt.jog
  error_message.jog
  embed_promo.jog
  print_int.jog
  interp_literal.jog
  cmp_ordering.jog
  ordering_local.jog
)

pass=0
fail=0
for src in "${examples[@]}"; do
  name="${src%.jog}"
  bin="$OUT/$name"
  log="$OUT/$name.log"
  cap="$OUT/$name.cap"
  if "$JOG" build "examples/$src" -o "$bin" >"$log" 2>&1 && timeout -k 5 30 "$bin" >"$cap" 2>&1; then
    if [ -f "examples/$name.out" ]; then
      if diff -u "examples/$name.out" "$cap" >"$log.diff" 2>&1; then
        pass=$((pass + 1))
        printf 'PASS %s\n' "$name"
      else
        fail=$((fail + 1))
        printf 'DIFF %s\n' "$name"
        head -8 "$log.diff" | sed 's/^/    /'
      fi
    else
      pass=$((pass + 1))
      printf 'PASS %s\n' "$name"
    fi
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$name"
    tail -3 "$log" | sed 's/^/    /'
    if [ -s "$cap" ]; then
      head -8 "$cap" | sed 's/^/    /'
    fi
  fi
done
echo "examples_smoke: ${pass} passed, ${fail} failed"
if (( fail > 0 )); then
  exit 1
fi
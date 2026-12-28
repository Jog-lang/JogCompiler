#!/usr/bin/env bash
# JOG-002.24 gate: check must diagnose unknown methods and `!!` on
# non-optional receivers (both were silently accepted), while legit receivers
# (promotion, optional unwrap, error iface, generics) stay clean.
# Runnable locally from the repo root: bash scripts/check_diag_smoke.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JOG="${JOG_SMOKE:-$ROOT/zig-out/bin/jog}"
fixtures="$ROOT/testdata/check_diags"

fail=0

# name|expected-diagnostic-substring
negatives=(
  "unknown_method.jog|unknown method 'nosuchmethod'"
  "unwrap_nonoptional.jog|requires an optional type"
  "print_float.jog|print expects str, bytes, or an integer scalar, got 'f64'"
  "print_struct.jog|print expects str, bytes, or an integer scalar, got 'S'"
  "print_i8.jog|print expects str, bytes, or an integer scalar, got 'i8'"
  "print_multiarg.jog|print takes exactly one argument"
  "interp_runtime.jog|runtime interpolation is not supported yet"
  "const_overflow.jog|constant overflow"
  "const_divzero.jog|division by zero"
  "const_shift.jog|constant shift past bit width"
  "join_valued.jog|task.join() has no value"
  "expecteq_int.jog|does not match parameter type"
  "return_mismatch.jog|cannot return"
  "fn_value_return_mismatch.jog|cannot return"
  "arg_mismatch.jog|does not match parameter type"
  "context_missing.jog|missing context"
  "context_binding.jog|context bindings are not supported yet"
  "when_wildcard.jog|wildcard _ arms"
  "when_nonenum.jog|when requires an enum subject"
  "when_unknown_variant.jog|unknown variant"
  "when_value_noelse.jog|requires an else arm"
)

for entry in "${negatives[@]}"; do
  src="${entry%%|*}"
  want="${entry#*|}"
  set +e
  out=$("$JOG" check --diag=json "$fixtures/$src" 2>&1)
  status=$?
  set -e
  if (( status == 0 )) || [[ "$out" != *"$want"* ]]; then
    printf 'FAIL %s: expected diag containing "%s" (exit %d)\n' "$src" "$want" "$status"
    printf '%s\n' "$out" | sed 's/^/    /'
    fail=$((fail + 1))
  else
    printf 'PASS %s (diagnosed, exit %d)\n' "$src" "$status"
  fi
done

# Legit receivers must not be reported: promoted methods, optional unwrap,
# the error interface, and generic-instance method calls.
positives=(embed_promo.jog force_unwrap.jog error_message.jog generics.jog list_zero_push.jog interp_literal.jog)
for src in "${positives[@]}"; do
  if ! "$JOG" check "$ROOT/examples/$src" >/dev/null 2>&1; then
    printf 'FAIL positive %s: check rejected it\n' "$src"
    fail=$((fail + 1))
  else
    printf 'PASS positive %s\n' "$src"
  fi
done

echo "check_diag_smoke: ${fail} failure(s)"
if (( fail > 0 )); then
  exit 1
fi
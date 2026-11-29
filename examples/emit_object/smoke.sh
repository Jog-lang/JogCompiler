#!/usr/bin/env bash
# JOG-246: emit-object → .a → build --object with body elision.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
JOG="${JOG:-$ROOT/zig-out/bin/jog}"
OUT="$ROOT/out/emit_object"
mkdir -p "$OUT" "$ROOT/examples/emit_object/lib/obj/linux-x64"
"$JOG" emit-object "$ROOT/examples/emit_object/lib" -o "$ROOT/examples/emit_object/lib/obj/linux-x64/addlib.a"
"$JOG" build "$ROOT/examples/emit_object/app" -o "$OUT/app" \
  --object "$ROOT/examples/emit_object/lib/obj/linux-x64/addlib.a"
"$OUT/app"

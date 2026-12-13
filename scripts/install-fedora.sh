#!/usr/bin/env bash
# Refresh the Fedora jog-v2 installation from this tree.
#
# Installs:
#   ~/.local/bin/jog-v2-bin   the tip compiler binary (jog-v2 is a symlink to it)
#   ~/.local/std              staged std mirror
#   ~/.local/core             staged core mirror
#
# Usage:  scripts/install-fedora.sh [--skip-build]
# Run from a Fedora checkout of the Zig product line (develop / v2).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO_ROOT/zig-out/bin/jog"
PREFIX="${HOME}/.local"

if [[ "${1:-}" != "--skip-build" ]]; then
  # -Dbindgen=false: jog-bindgen links system libclang (clang-devel), which many
  # Fedora boxes lack; the jog binary itself does not need it.
  echo "==> zig build -Dbindgen=false"
  (cd "$REPO_ROOT" && zig build -Dbindgen=false)
fi

if [[ ! -x "$BIN" ]]; then
  echo "error: $BIN not found; run zig build first" >&2
  exit 1
fi

echo "==> install binary -> $PREFIX/bin/jog-v2-bin"
cp "$BIN" "$PREFIX/bin/jog-v2-bin"
chmod +x "$PREFIX/bin/jog-v2-bin"
if [[ ! -L "$PREFIX/bin/jog-v2" ]]; then
  ln -s "$PREFIX/bin/jog-v2-bin" "$PREFIX/bin/jog-v2"
fi

echo "==> stage std -> $PREFIX/std, core -> $PREFIX/core"
rm -rf "$PREFIX/std" "$PREFIX/core"
cp -r "$REPO_ROOT/std" "$PREFIX/std"
cp -r "$REPO_ROOT/core" "$PREFIX/core"

echo "==> installed: $("$PREFIX/bin/jog-v2" version)"
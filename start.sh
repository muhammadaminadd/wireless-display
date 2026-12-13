#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ ! -x "$ROOT_DIR/dist/mac-sender" || ! -x "$ROOT_DIR/dist/mac-capture" ]]; then
  echo "[*] Binaries not found — building first..."
  "$ROOT_DIR/build.sh"
fi

exec "$ROOT_DIR/dist/mac-sender" "$@"

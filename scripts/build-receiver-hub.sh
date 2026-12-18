#!/usr/bin/env bash
# Build the optional Go receiver hub into the trusted user-level binary path.
# Usage:
#   scripts/build-receiver-hub.sh
#   S2T_GO_BINARY=/path/to/s2t-receiver-hub scripts/build-receiver-hub.sh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="${S2T_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/nvim/s2t}"
OUT="${S2T_GO_BINARY:-$DATA_DIR/bin/s2t-receiver-hub}"

if ! command -v go >/dev/null 2>&1; then
  echo "FAIL go toolchain not found in PATH" >&2
  exit 1
fi

mkdir -p "$(dirname -- "$OUT")"
(
  cd "$ROOT/receiver"
  go build -trimpath -ldflags="-s -w" -o "$OUT" .
)
# Trusted local binary permissions: owner rwx only; manager rejects group/world writable.
chmod 0700 "$OUT"
echo "BUILT $OUT"
"$OUT" version

#!/usr/bin/env bash
# Standalone install/update + verification for S2T receiver plugins without Neovim.
# Usage:
#   scripts/install-receiver-plugins.sh [--agents claude,pi,omp] [--verify-only] [--json]
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 "$ROOT/scripts/install-receiver-plugins.py" "$@"

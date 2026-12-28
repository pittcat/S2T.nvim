#!/usr/bin/env bash
# Install/verify/uninstall S2T.nvim agent skills into agent skill roots.
# Usage:
#   skills/install.sh [--dest DIR ...] [--skill NAME ...] [--verify-only] [--dry-run] [--uninstall] [--json]
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$ROOT/install.py" "$@"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# The project virtual environment; a linked worktree without one uses the main checkout's.
PYTHON="${CYRINX_PYTHON:-$ROOT_DIR/.venv/bin/python}"
if [ ! -x "$PYTHON" ]; then
    PYTHON="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/.venv/bin/python"
fi

./scripts/check-claims.sh
"$PYTHON" scripts/check-doc-links.py
./scripts/format-check.sh
./scripts/lint.sh
./scripts/check-api-inventory.sh --test
./scripts/check-api-inventory.sh
swift test

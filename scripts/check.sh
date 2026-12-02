#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# The project virtual environment, chosen in the same order as scripts/check-api-inventory.sh:
# CYRINX_PYTHON, the active venv, this checkout's .venv, then the main checkout's.
if [ -n "${CYRINX_PYTHON:-}" ]; then
    PYTHON="$CYRINX_PYTHON"
elif [ -n "${VIRTUAL_ENV:-}" ] && [ -x "$VIRTUAL_ENV/bin/python" ]; then
    PYTHON="$VIRTUAL_ENV/bin/python"
elif [ -x "$ROOT_DIR/.venv/bin/python" ]; then
    PYTHON="$ROOT_DIR/.venv/bin/python"
else
    PYTHON="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/.venv/bin/python"
    [ -x "$PYTHON" ] || {
        echo "check.sh requires a Python virtual environment; create one with: python3 -m venv .venv" >&2
        exit 2
    }
fi

./scripts/check-claims.sh
"$PYTHON" scripts/check-doc-links.py
./scripts/format-check.sh
./scripts/lint.sh
./scripts/check-api-inventory.sh --test
./scripts/check-api-inventory.sh
swift test

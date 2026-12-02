#!/usr/bin/env bash
# Resolve a merge that conflicts in docs/api-inventory.json and
# docs/API_INVENTORY.md (see scripts/resolve-api-inventory.py for the rules).
#
# Usage:
#   scripts/resolve-api-inventory.sh [--ours REF --theirs REF] [--base REF]
#                                    [--no-regenerate] [--force-overwrite]
#       During a stopped merge (defaults: HEAD and MERGE_HEAD), or for any two
#       refs given explicitly. Refuses to replace staged or unstaged edits to
#       the two files unless --force-overwrite is given.
#       Writes both files from the two sides, regenerates technical fields from
#       the working tree, runs scripts/check-api-inventory.sh, and stages both
#       files only if the check passes.
#   scripts/resolve-api-inventory.sh --merge-driver %O %A %B %P
#       Git merge driver form; see scripts/install-inventory-merge-driver.sh.
#
# Exit codes: 0 resolved (and staged); 1 a conflict a person must settle, or
# the check failed; 2 usage error or no Python virtual environment.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PYTHONDONTWRITEBYTECODE=1

if [[ -n "${CYRINX_PYTHON:-}" ]]; then
    PYTHON_BIN="$CYRINX_PYTHON"
elif [[ -n "${VIRTUAL_ENV:-}" && -x "$VIRTUAL_ENV/bin/python" ]]; then
    PYTHON_BIN="$VIRTUAL_ENV/bin/python"
elif [[ -x "$ROOT_DIR/.venv/bin/python" ]]; then
    PYTHON_BIN="$ROOT_DIR/.venv/bin/python"
else
    GIT_COMMON_DIR="$(git -C "$ROOT_DIR" rev-parse --path-format=absolute --git-common-dir)"
    COMMON_WORKTREE_ROOT="$(dirname "$GIT_COMMON_DIR")"
    if [[ -x "$COMMON_WORKTREE_ROOT/.venv/bin/python" ]]; then
        PYTHON_BIN="$COMMON_WORKTREE_ROOT/.venv/bin/python"
    else
        echo "resolve-api-inventory requires a Python virtual environment." >&2
        echo "Create .venv with: python3 -m venv .venv" >&2
        exit 2
    fi
fi

exec "$PYTHON_BIN" "$ROOT_DIR/scripts/resolve-api-inventory.py" "$@"

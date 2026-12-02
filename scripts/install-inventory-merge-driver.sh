#!/usr/bin/env bash
# Register scripts/resolve-api-inventory.sh as the git merge driver that
# .gitattributes names for docs/api-inventory.json and docs/API_INVENTORY.md.
# The setting is local to this clone (shared by its worktrees). Equivalent to:
#
#   git config merge.api-inventory.driver './scripts/resolve-api-inventory.sh --merge-driver %O %A %B %P'
#
# Without it, git merges the two files as ordinary text, exactly as before.
# Remove it with: git config --unset merge.api-inventory.driver
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
git -C "$ROOT_DIR" config merge.api-inventory.name "Cyrinx API inventory (scripts/resolve-api-inventory.sh)"
git -C "$ROOT_DIR" config merge.api-inventory.driver \
    './scripts/resolve-api-inventory.sh --merge-driver %O %A %B %P'
echo "registered merge driver: $(git -C "$ROOT_DIR" config merge.api-inventory.driver)"

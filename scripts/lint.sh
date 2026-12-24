#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
# shellcheck source=scripts/swiftlint-version.sh
source "$ROOT_DIR/scripts/swiftlint-version.sh"
check_swiftlint_version

# From /tmp on a Mac, a link to /private/tmp, SwiftLint 0.65.1 matches none of the baseline's
# files and reports all of its old violations as new (#243).
if [[ "$(pwd -P)" == /private/tmp/* ]]; then
    echo "SwiftLint cannot match its baseline in a checkout under /tmp; use one elsewhere." >&2
    exit 2
fi

swiftlint lint --strict --config .swiftlint.yml --baseline .swiftlint-baseline.json --no-cache
./scripts/check-swiftlint-baseline.sh
shellcheck scripts/*.sh scripts/ci/*.sh

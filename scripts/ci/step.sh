#!/usr/bin/env bash
# Run one CI gate, showing its output and keeping a copy in $CYRINX_CI_LOGS/<name>.log (default
# artifacts/ci-logs/ at the repository root, wherever the gate runs from), so a failed job can
# upload every gate's full log as an artifact. Git ignores artifacts/, so the logs never make a
# clean checkout look modified to a gate that checks. The gate's own exit status is returned.
#
#   scripts/ci/step.sh <name> <command> [arguments...]
set -euo pipefail

if [ "$#" -lt 2 ]; then
    echo "usage: $0 <name> <command> [arguments...]" >&2
    exit 2
fi
name="$1"
shift
logs="${CYRINX_CI_LOGS:-$(cd "$(dirname "$0")/../.." && pwd)/artifacts/ci-logs}"
mkdir -p "$logs"
set +e
"$@" 2>&1 | tee "$logs/$name.log"
status="${PIPESTATUS[0]}"
set -e
echo "== $name exited with status $status" | tee -a "$logs/$name.log"
exit "$status"

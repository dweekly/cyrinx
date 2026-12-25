#!/usr/bin/env bash
# Print a `swift test --filter` pattern for the suites in the files that give a test a time limit.
# Prints nothing when no file does. Name the files relative to Tests/CyrinxTests.
#
#   scripts/ci/timed-suites.sh <file>...
#
# Swift Testing starts every test at once, and a limit's clock runs while its test waits for a
# thread. On 2026-12-24 every one of the 864 tests took 211 s or more in a run of the whole package on a
# hosted Mac, and one with a limit of a minute failed without having done anything wrong. So the
# callers run these suites by themselves, and the others in a run of their own.
# (SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH would limit how many start at once, but the
# hosted Macs' Swift 6.2 does not have it.)
set -euo pipefail
cd "$(dirname "$0")/../../Tests/CyrinxTests"
suites=""
for file in "$@"; do
    grep -q '\.timeLimit(' "$file" || continue
    found="$(sed -nE 's/^ *(@Suite.* |final )?(struct|class) ([A-Za-z0-9_]+Tests)([ :{].*)?$/\3/p' "$file")"
    [ -n "$found" ] || { echo "no suite name found in $file, which has a time limit" >&2; exit 1; }
    for suite in $found; do suites="${suites:+$suites|}$suite"; done
done
[ -z "$suites" ] || echo "Cyrinx(Messaging)?Tests\\.($suites)/"

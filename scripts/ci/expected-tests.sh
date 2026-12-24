#!/usr/bin/env bash
# Print how many tests files in Tests/CyrinxTests hold: Swift Testing's @Test, then XCTest's.
#
#   scripts/ci/expected-tests.sh <file>...
#
# A run must report these counts: a file compiled out by `#if`, or a suite a filter misses, would
# otherwise go unnoticed. Tests in an `#if os(iOS)` block are not counted: neither macOS nor Linux
# compiles them.
set -euo pipefail
cd "$(dirname "$0")/../../Tests/CyrinxTests"
swift_testing=0
xctest=0
for file in "$@"; do
    found="$(awk '/^ *#if os\(iOS\)$/ { ios = 1 } !ios { print } /^ *#endif/ { ios = 0 }' "$file" |
        grep -c '@Test' || true)"
    swift_testing=$((swift_testing + found))
    # XCTest methods are counted only in the files that import XCTest.
    if grep -qx 'import XCTest' "$file"; then
        found="$(grep -cE '^ *func test' "$file" || true)"
        xctest=$((xctest + found))
    fi
done
echo "$swift_testing $xctest"

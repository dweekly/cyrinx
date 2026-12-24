#!/usr/bin/env bash
# Print how many tests files hold: Swift Testing's @Test, then XCTest's. Name them relative to
# Tests/CyrinxTests.
#
#   scripts/ci/expected-tests.sh <file>...
#
# A run must report these counts: a file compiled out by `#if`, or a suite a filter misses, would
# otherwise go unnoticed. Tests in an `#if os(iOS)` block are not counted: neither macOS nor Linux
# compiles them. Nor, on macOS, are those in an `#if !os(macOS)` block. A file that does not exist is
# an error: SwiftPM only warns about one, so its tests would drop out of both the run and the count.
# So is a test file in a subdirectory, which the callers' lists would miss.
set -euo pipefail
cd "$(dirname "$0")/../../Tests/CyrinxTests"
nested="$(find . -mindepth 2 -name '*.swift')"
[ -z "$nested" ] || { echo "move these to Tests/CyrinxTests itself: $nested" >&2; exit 1; }
mac=0
[ "$(uname)" != Darwin ] || mac=1
swift_testing=0
xctest=0
for file in "$@"; do
    [ -r "$file" ] || { echo "no test file $file; is a list in Package.swift out of date?" >&2; exit 1; }
    found="$(awk -v mac="$mac" '/^ *#if os\(iOS\)$/ { out = 1 } /^ *#if !os\(macOS\)$/ { out = mac }
        !out { print } /^ *#endif/ { out = 0 }' "$file" |
        grep -c '@Test' || true)"
    swift_testing=$((swift_testing + found))
    # XCTest methods are counted only in the files that import XCTest.
    if grep -qx 'import XCTest' "$file"; then
        found="$(grep -cE '^ *func test' "$file" || true)"
        xctest=$((xctest + found))
    fi
done
echo "$swift_testing $xctest"

#!/usr/bin/env bash
# Run the package's tests as CI does: every seed, optimized, with assertions, no sanitizer.
#
#   ./scripts/test-package.sh [--mac-only]
#
# On macOS this is the whole suite, like `swift test`, but several times faster to run. On Linux
# the package's test target holds only the tests of the C core (see Package.swift).
#
# --mac-only runs the tests that need Apple frameworks and the C core tests most likely to behave
# differently on macOS (`macCoreTests` in Package.swift). A pull request's checks run that on a
# Mac and all the C core tests on Linux; after a merge the whole suite runs on a Mac.
#
# Fails if a test is skipped or if any that the files hold did not run. Set CYRINX_TEST_LOGS to a
# directory to keep the log and the Swift Testing report there.
set -euo pipefail

mac_only=0
case "${1:-}" in
"") ;;
--mac-only) mac_only=1 ;;
*)
    echo "usage: $0 [--mac-only]" >&2
    exit 2
    ;;
esac
cd "$(dirname "$0")/.."
unset CYRINX_TEST_SEED_LIMIT CYRINX_TEST_FILES

# listed <name>: the files in one of Package.swift's lists.
listed() {
    local files
    files="$(sed -n "/^let $1 = \[/,/^\]/s/.*\"\(.*\.swift\)\".*/\1/p" Package.swift)"
    [ -n "$files" ] || { echo "Package.swift lists no $1" >&2; exit 1; }
    echo "$files"
}
apple="$(listed appleOnlyTests)"
if [ "$mac_only" -eq 1 ]; then
    [ "$(uname)" = Darwin ] || { echo "$0: --mac-only needs macOS" >&2; exit 2; }
    export CYRINX_TEST_FILES=mac
    core="$(listed macCoreTests)"
    files="$apple"$'\n'"$core"
else
    files="$(cd Tests/CyrinxTests && printf '%s\n' *.swift)"
    [ "$(uname)" != Linux ] || files="$(echo "$files" | grep -vxF "$apple")"
fi
# The messaging library's own test target runs everywhere, whatever Package.swift's lists hold.
files+=$'\n'"$(cd Tests/CyrinxTests && printf '%s\n' ../CyrinxMessagingTests/*.swift)"
# shellcheck disable=SC2086 # one word per file
counts="$(scripts/ci/expected-tests.sh $files)" # on its own line, so that its failure stops this
read -r swift_testing xctest <<<"$counts"

work="$(mktemp -d "${TMPDIR:-/tmp}/cyrinx-tests.XXXXXX")"
trap 'rm -rf "$work"' EXIT
logs="${CYRINX_TEST_LOGS:-$work}"
mkdir -p "$logs/xunit"
log="$logs/swift-test.log"
flags=(-Xcc -O2 -Xswiftc -O -Xswiftc -assert-config -Xswiftc Debug)
# Its own directory, so that neither build throws away the other's files.
[ "$mac_only" -eq 0 ] || flags+=(--build-path .build/mac-only)

# Building only the test product leaves out the example programs.
swift build --product cyrinxPackageTests "${flags[@]}"
# Tests with a time limit run by themselves, not in a queue with all the others.
# shellcheck disable=SC2086 # one word per file
timed="$(scripts/ci/timed-suites.sh $files)"
rest=()
: >"$log"
if [ -n "$timed" ]; then
    swift test --skip-build "${flags[@]}" --filter "$timed" --xunit-output "$logs/xunit/TEST-timed.xml" 2>&1 |
        tee -a "$log"
    rest=(--skip "$timed")
fi
swift test --skip-build "${flags[@]}" ${rest[@]+"${rest[@]}"} --xunit-output "$logs/xunit/TEST-root.xml" 2>&1 |
    tee -a "$log"

# One line for each run and test target.
ran="$(sed -nE 's/.*Test run with ([0-9]+) tests.*/\1/p' "$log" | awk '{ sum += $1 } END { print sum + 0 }')"
if [ "$ran" -ne "$swift_testing" ]; then
    echo "expected $swift_testing Swift Testing tests to run (@Test in Tests), found $ran" >&2
    exit 1
fi
# Swift Testing counts a skipped or cancelled test as run. A symbol outside ASCII precedes "Test" or
# "Suite" in its lines, not in a test's own output, which may say "skipped" too.
if LC_ALL=C grep -E '[^[:alnum:][:space:][:punct:]] +(Test|Suite) .* (skipped[.:]|was cancelled after)' "$log" >&2; then
    echo "a skipped test has not passed" >&2
    exit 1
fi
if [ "$xctest" -gt 0 ] && ! grep -q "Executed $xctest tests, with 0 failures" "$log"; then
    echo "expected $xctest XCTest tests to run and none to be skipped" >&2
    exit 1
fi
echo "$swift_testing Swift Testing and $xctest XCTest tests passed."

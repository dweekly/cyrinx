#!/usr/bin/env bash
# Run the whole Swift and C test suite under AddressSanitizer and ThreadSanitizer.
#
#   ./scripts/test-sanitizers.sh [address|thread] [--apple-only | --threaded-only]
#
# With no sanitizer named both run, one after the other. Set CYRINX_SANITIZER_LOGS to a directory
# to keep each run's full log there.
#
# On Linux the package's test target holds only the tests of the C core (see Package.swift).
# --apple-only, on macOS, runs the rest: the suites in the files Package.swift lists as Apple
# only. A pull request's checks do both.
#
# --threaded-only runs just the tests in files that start threads or tasks, or that use an object
# all tests share (Swift makes that say `nonisolated(unsafe)`): minutes instead of a quarter of an
# hour under the thread sanitizer. The others use their own objects from one thread, so inside the
# C core they can race only through its global memory, and scripts/check-shared-state.sh fails if
# that grows. A pull request runs those two; the whole suite runs after a merge.
#
# The C core is compiled into the Swift package, so `swift test --sanitize` instruments both.
# A sanitizer report fails the run: AddressSanitizer aborts the process, ThreadSanitizer is told
# to, and the log is searched for either banner in case one was printed without stopping.
#
# Before the suites run, two tiny programs with a known heap overflow and a known data race are
# compiled and run under the same sanitizers. Each must be caught. That proves the toolchain's
# sanitizers are working here, so a clean result below means something.
#
# Each sanitizer builds into its own directory under .build, leaving the normal build alone.
#
# Optimized build. The C core is compiled at -O2 and the Swift code at -O, with assertions kept.
# A debug build spends most of its time in unoptimized signal-processing loops: on 2026-12-24 one
# clock-offset test took 168 CPU seconds under ThreadSanitizer in a debug build and 17 at -O1. Going
# from -O1 to -O2 saved another quarter of the address sanitizer's test time.
#
# Reduced seeds. Tests tagged `manySeeds` (Tests/CyrinxTests/SanitizerRunSupport.swift) run
# hundreds or thousands of seeded simulations; under the sanitizers that took most of half an
# hour. Here they run their first CYRINX_TEST_SEED_LIMIT seeds instead (default 100, override by
# setting it). A few tests that repeat one long computation for inputs taking the same path
# (`testCases` in the same file) run one or two of them. The full seed counts,
# and the convergence bounds measured over them, run in `swift test` and ./scripts/check.sh.
# Set CYRINX_TEST_SEED_LIMIT=1000000 to run every seed here too.
set -euo pipefail

sanitizers=(address thread)
apple_only=0
threaded_only=0
for arg in "$@"; do
    case "$arg" in
    address | thread) sanitizers=("$arg") ;;
    --apple-only) apple_only=1 ;;
    --threaded-only) threaded_only=1 ;;
    *)
        echo "usage: $0 [address|thread] [--apple-only | --threaded-only]" >&2
        exit 2
        ;;
    esac
done
if [ "$apple_only" -eq 1 ] && [ "$threaded_only" -eq 1 ]; then
    echo "$0: give --apple-only or --threaded-only, not both" >&2
    exit 2
fi

c_level=-O2 # for the C core and for the known defects that must be caught

export CYRINX_TEST_SEED_LIMIT="${CYRINX_TEST_SEED_LIMIT:-100}"
echo "many-seed tests run their first $CYRINX_TEST_SEED_LIMIT seeds under the sanitizers (CYRINX_TEST_SEED_LIMIT)"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

work="$(mktemp -d "${TMPDIR:-/tmp}/cyrinx-sanitizers.XXXXXX")"
trap 'rm -rf "$work"' EXIT
logs="${CYRINX_SANITIZER_LOGS:-$work}"
mkdir -p "$logs"

cat >"$work/overflow.c" <<'EOF'
#include <stdlib.h>
int main(void) {
    volatile char *bytes = malloc(8);
    bytes[8] = 1; /* one past the end */
    free((void *)bytes);
    return 0;
}
EOF

cat >"$work/race.c" <<'EOF'
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
static volatile int shared; /* volatile: every pass of the loop is a write the sanitizer sees */
static atomic_int ready;
static void *bump(void *unused) {
    (void)unused;
    /* Start together, so the writes overlap in time. Relaxed operations order nothing else. */
    atomic_fetch_add_explicit(&ready, 1, memory_order_relaxed);
    while (atomic_load_explicit(&ready, memory_order_relaxed) < 2) {
    }
    for (int i = 0; i < 100000; i++)
        shared++; /* written by two threads with no lock */
    return NULL;
}
int main(void) {
    pthread_t first, second;
    if (pthread_create(&first, NULL, bump, NULL) != 0 || pthread_create(&second, NULL, bump, NULL) != 0) {
        fprintf(stderr, "cannot start the control's threads\n");
        return 2; /* ends the first thread, which would wait for the second for ever */
    }
    pthread_join(first, NULL);
    pthread_join(second, NULL);
    return 0;
}
EOF

# The thread sanitizer in Swift's Linux toolchain refers to the blocks and dispatch libraries.
control_libraries=()
if [ "$(uname)" = Linux ]; then
    swift_libraries="$(dirname "$(dirname "$(readlink -f "$(command -v swift)")")")/lib/swift/linux"
    control_libraries=(-L "$swift_libraries" "-Wl,-rpath,$swift_libraries" -ldispatch -lBlocksRuntime)
    # On Linux the address sanitizer also reports leaks. XCTest leaks a few objects of its own.
    echo "leak:libXCTest" >"$work/leaks.txt"
    export LSAN_OPTIONS="suppressions=$work/leaks.txt:print_suppressions=0"
fi

# must_catch <sanitizer> <source> <banner>
must_catch() {
    local sanitizer="$1" source="$2" banner="$3"
    clang -std=c11 -g "$c_level" "-fsanitize=$sanitizer" "$source" -o "$work/control-$sanitizer" \
        ${control_libraries[@]+"${control_libraries[@]}"}
    # The shell prints an "Abort trap" notice here: that is the sanitizer stopping the program.
    local log="$work/control-$sanitizer.log" status=0
    TSAN_OPTIONS="halt_on_error=1" "$work/control-$sanitizer" >"$log" 2>&1 || status=$?
    if [ "$status" -eq 0 ] || ! grep -q "$banner" "$log"; then
        if [ "$status" -eq 0 ]; then
            echo "self-check failed: the $sanitizer sanitizer let a known defect run to completion" >&2
        else
            echo "self-check failed: the $sanitizer sanitizer stopped (status $status) without its report" >&2
        fi
        echo "its output:" >&2
        cat "$log" >&2
        exit 1
    fi
    echo "self-check: the $sanitizer sanitizer caught a known defect"
}

must_catch address "$work/overflow.c" "AddressSanitizer"
must_catch thread "$work/race.c" "ThreadSanitizer"

# The test files this run covers. Package.swift lists those that need Apple frameworks.
apple_files="$(sed -n '/appleOnlyTests = \[/,/\]/s/.*"\(.*\.swift\)".*/\1/p' Package.swift)"
[ -n "$apple_files" ] || { echo "Package.swift lists no Apple-only tests" >&2; exit 1; }
if [ "$apple_only" -eq 1 ]; then
    files="$apple_files"
    export CYRINX_TEST_FILES=apple-only # Package.swift: compile these and their helpers only
else
    files="$(cd Tests/CyrinxTests && printf '%s\n' *.swift)"
    [ "$(uname)" != Linux ] || files="$(echo "$files" | grep -vxF "$apple_files")"
    # The messaging library's own target.
    files+=$'\n'"$(cd Tests/CyrinxTests && printf '%s\n' ../CyrinxMessagingTests/*.swift)"
fi
if [ "$threaded_only" -eq 1 ]; then
    files="$(cd Tests/CyrinxTests && echo "$files" |
        xargs grep -lE 'Thread\b|Dispatch|OperationQueue|pthread_create|TaskGroup|async let|\bTask\b|nonisolated\(unsafe\)|Measure\.(sounder|impulseResponse)')"
fi

# Their suites, as one --filter when this is not the whole target.
filter=()
if [ "$apple_only" -eq 1 ] || [ "$threaded_only" -eq 1 ]; then
    suites=""
    for file in $files; do
        found="$(sed -nE 's/^ *(@Suite.* |final )?(struct|class) ([A-Za-z0-9_]+Tests)([ :{].*)?$/\3/p' "Tests/CyrinxTests/$file")"
        if [ -z "$found" ] && grep -Eq '@Test|: XCTestCase' "Tests/CyrinxTests/$file"; then
            echo "no suite name found in $file, so its tests would not run" >&2
            exit 1
        fi
        for suite in $found; do suites="${suites:+$suites|}$suite"; done
    done
    filter=(--filter "Cyrinx(Messaging)?Tests\\.($suites)/")
    echo "suites: $suites"
fi

# How many tests must run, so that none goes missing unnoticed.
# shellcheck disable=SC2086 # one word per file
counts="$(scripts/ci/expected-tests.sh $files)" # on its own line, so that its failure stops this
read -r expected expected_xctest <<<"$counts"

# Tests with a time limit run by themselves, not in a queue with all the others.
# shellcheck disable=SC2086 # one word per file
timed="$(scripts/ci/timed-suites.sh $files)"
[ -z "$timed" ] || filter+=(--skip "$timed")

# run_suites <flag>...: the run, or both.
run_suites() {
    export TSAN_OPTIONS="halt_on_error=1"
    if [ -n "$timed" ]; then
        swift test --skip-build "$@" --filter "$timed" || return
    fi
    swift test --skip-build "$@" ${filter[@]+"${filter[@]}"}
}

optimized=(-Xcc "$c_level" -Xswiftc -O -Xswiftc -assert-config -Xswiftc Debug)
for sanitizer in "${sanitizers[@]}"; do
    log="$logs/$sanitizer.log"
    build=".build/sanitize-$sanitizer"
    [ "$apple_only" -eq 0 ] || build="$build-apple-only"
    flags=("--sanitize=$sanitizer" "${optimized[@]}" --build-path "$build")
    echo "== swift test --sanitize=$sanitizer"
    # Building only the test product leaves out the example programs.
    if ! { swift build --product cyrinxPackageTests "${flags[@]}" &&
        run_suites "${flags[@]}"; } \
        >"$log" 2>&1; then
        # The whole log: the failing assertion can be far above the last lines, and the log is
        # deleted when this script exits unless CYRINX_SANITIZER_LOGS keeps it.
        cat "$log" >&2
        echo "the test suite failed under the $sanitizer sanitizer" >&2
        exit 1
    fi
    if grep -E "AddressSanitizer|ThreadSanitizer" "$log" >&2; then
        echo "the $sanitizer sanitizer reported a defect" >&2
        exit 1
    fi
    grep -E "Test run with|Executed $expected_xctest tests" "$log" | uniq
    # One line for each run and test target.
    ran="$(sed -nE 's/.*Test run with ([0-9]+) tests.*/\1/p' "$log" | awk '{ sum += $1 } END { print sum + 0 }')"
    if [ "$ran" -ne "$expected" ]; then
        echo "expected $expected Swift Testing tests to run (@Test in Tests), found $ran" >&2
        exit 1
    fi
    # Swift Testing counts a skipped or cancelled test as run. A symbol outside ASCII precedes "Test" or
    # "Suite" in its lines, not in a test's own output, which may say "skipped" too.
    if LC_ALL=C grep -E '[^[:alnum:][:space:][:punct:]] +(Test|Suite) .* (skipped[.:]|was cancelled after)' "$log" >&2; then
        echo "a skipped test has not passed" >&2
        exit 1
    fi
    if [ "$expected_xctest" -gt 0 ] && ! grep -q "Executed $expected_xctest tests, with 0 failures" "$log"; then
        echo "expected $expected_xctest XCTest tests to run and none to be skipped" >&2
        exit 1
    fi
done
echo "No report under: ${sanitizers[*]}."

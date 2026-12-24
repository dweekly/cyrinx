#!/usr/bin/env bash
# Run the whole Swift and C test suite under AddressSanitizer and ThreadSanitizer.
#
#   ./scripts/test-sanitizers.sh [address|thread]
#
# With no argument both run, one after the other; CI runs each in its own job. Set
# CYRINX_SANITIZER_LOGS to a directory to keep each run's full log there.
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
# Optimized build. The C core is compiled at -O1 and the Swift code at -O, with assertions kept.
# A debug build spends most of its time in unoptimized signal-processing loops: on 2026-12-24 one
# clock-offset test took 168 CPU seconds under ThreadSanitizer in a debug build and 17 in this one.
#
# Reduced seeds. Tests tagged `manySeeds` (Tests/CyrinxTests/SessionConnectionSupport.swift) run
# hundreds or thousands of seeded simulations; under the sanitizers that took most of half an
# hour. Here they run their first CYRINX_TEST_SEED_LIMIT seeds instead (default 100, override by
# setting it); one that simulates audio for each seed runs a tenth of that. The memory and race checks still cover every code path those tests reach; the
# full seed counts, and the convergence bounds measured over them, run in `swift test` and
# ./scripts/check.sh. Set CYRINX_TEST_SEED_LIMIT=1000000 to run every seed here too.
set -euo pipefail

case "${1:-both}" in
both) sanitizers=(address thread) ;;
address | thread) sanitizers=("$1") ;;
*)
    echo "usage: $0 [address|thread]" >&2
    exit 2
    ;;
esac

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
static int shared;
static void *bump(void *unused) {
    (void)unused;
    for (int i = 0; i < 100000; i++)
        shared++; /* written by two threads with no lock */
    return NULL;
}
int main(void) {
    pthread_t first, second;
    pthread_create(&first, NULL, bump, NULL);
    pthread_create(&second, NULL, bump, NULL);
    pthread_join(first, NULL);
    pthread_join(second, NULL);
    return 0;
}
EOF

# must_catch <sanitizer> <source> <banner>
must_catch() {
    local sanitizer="$1" source="$2" banner="$3"
    clang -std=c11 -g -O1 "-fsanitize=$sanitizer" "$source" -o "$work/control-$sanitizer"
    # The shell prints an "Abort trap" notice here: that is the sanitizer stopping the program.
    if TSAN_OPTIONS="halt_on_error=1" "$work/control-$sanitizer" >"$work/control-$sanitizer.log" 2>&1; then
        echo "self-check failed: the $sanitizer sanitizer let a known defect run to completion" >&2
        exit 1
    fi
    if ! grep -q "$banner" "$work/control-$sanitizer.log"; then
        echo "self-check failed: the $sanitizer sanitizer stopped without its report" >&2
        exit 1
    fi
    echo "self-check: the $sanitizer sanitizer caught a known defect"
}

must_catch address "$work/overflow.c" "AddressSanitizer"
must_catch thread "$work/race.c" "ThreadSanitizer"

optimized=(-Xcc -O1 -Xswiftc -O -Xswiftc -assert-config -Xswiftc Debug)
for sanitizer in "${sanitizers[@]}"; do
    log="$logs/$sanitizer.log"
    echo "== swift test --sanitize=$sanitizer"
    if ! TSAN_OPTIONS="halt_on_error=1" swift test "--sanitize=$sanitizer" "${optimized[@]}" \
        --build-path ".build/sanitize-$sanitizer" >"$log" 2>&1; then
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
    grep -E "Executed [0-9]+ tests|Test run with" "$log" | tail -2
done
echo "The whole suite ran with no report under: ${sanitizers[*]}."

#!/usr/bin/env bash
# Run the research test suites under scratch/ against decoder libraries built
# from this checkout.
#
# ./scripts/check.sh does not run these. They build the C codec in their own
# ways: scratch/hw20k from a fixed list of source files, scratch/garage beside
# a research decoder. A change to Sources/CCyrinx or to the Python reference
# modem can therefore break them while every package test passes, as a new
# header did on 2026-11-22. Run this after such a change.
#
# Both libraries are rebuilt first, so the tests never run against a stale
# build, and a skipped test fails the run: most skips here mean a library was
# not found, which is the failure this script exists to catch.
#
# --retained also runs the retained-replay tier (scratch/garage/retained_measure.py),
# which compares the C measurements with the Python references on recordings kept
# outside the repository and fails if that archive is absent. It is separate so
# the checkout-only suites never depend on bench recordings.
#
# --portable runs only the suites that build what they need themselves and pass on Linux too.
# --mac-only runs only the other two, whose libraries are built as dylibs and which compare with
# numbers recorded on a Mac bit for bit. With neither, all run, which needs macOS.
#
# Needs numpy, scipy and pytest in the project virtual environment.
set -euo pipefail
RETAINED=0
MAC=1
PORTABLE=1
for arg in "$@"; do
    case "$arg" in
    --retained) RETAINED=1 ;;
    --portable) MAC=0 ;;
    --mac-only) PORTABLE=0 ;;
    *)
        echo "usage: $0 [--portable | [--retained] [--mac-only]]" >&2
        exit 2
        ;;
    esac
done
if [ "$MAC$PORTABLE" = 00 ] || [ "$RETAINED$MAC" = 10 ]; then
    echo "$0: --portable goes with neither --mac-only nor --retained" >&2
    exit 2
fi
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

# A linked worktree has no virtual environment of its own; use the main checkout's.
PYTHON="${CYRINX_PYTHON:-$ROOT_DIR/.venv/bin/python}"
if [ ! -x "$PYTHON" ]; then
    COMMON_DIR="$(git rev-parse --path-format=absolute --git-common-dir)"
    PYTHON="$(dirname "$COMMON_DIR")/.venv/bin/python"
fi
if [ ! -x "$PYTHON" ]; then
    echo "no Python at $PYTHON; create .venv or set CYRINX_PYTHON" >&2
    exit 2
fi
# The suites run from their own directories, so a relative path is fixed to this one first.
case "$PYTHON" in
/*) ;;
*) PYTHON="$ROOT_DIR/$PYTHON" ;;
esac

if [ "$MAC" -eq 1 ]; then
    CORE="Sources/CCyrinx"
    clang -std=c11 -O2 -dynamiclib -Dkiss_fft_scalar=double \
        -I"$CORE/include" -I"$CORE/kissfft" \
        "$CORE/cyrinx_bulk.c" "$CORE/cyrinx_fft.c" "$CORE/kissfft/kiss_fft.c" "$CORE/kissfft/kiss_fftr.c" \
        -o scratch/hw20k/libcyrinxbulk.dylib -lm
    CODEC_LIBRARY="$ROOT_DIR/scratch/hw20k/libcyrinxbulk.dylib"
    RESEARCH_LIBRARY="$ROOT_DIR/scratch/garage/libcyrinxclock.dylib"
    scratch/garage/build_clock_dylib.sh "$RESEARCH_LIBRARY" >/dev/null
    # The measurement core (cyrinx_measure*.c), for the garage parity tests.
    MEASURE_LIBRARY="$ROOT_DIR/scratch/garage/libcyrinxmeasure.dylib"
    clang -std=c11 -O2 -dynamiclib -Dkiss_fft_scalar=double \
        -I"$CORE/include" -I"$CORE/kissfft" -I"$CORE" \
        "$CORE"/cyrinx_measure*.c "$CORE/kissfft/kiss_fft.c" "$CORE/kissfft/kiss_fftr.c" \
        -o "$MEASURE_LIBRARY" -lm
fi

LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT
PIDS=()
SUITES=()

# Run one suite; fail on a failure or on any skip. pytest's output goes to the given log.
run_suite() {
    local directory="$1" log="$2"
    if ! (cd "$directory" && "$PYTHON" -m pytest -q -rs) >"$log" 2>&1; then
        echo "$directory: tests failed" >>"$log"
        return 1
    fi
    if grep -Eq '[0-9]+ skipped' "$log"; then
        echo "$directory: tests were skipped; a skipped test has not passed" >>"$log"
        return 1
    fi
}

# Start one suite. They share no files and each uses about one core, so all run at once.
start_suite() {
    run_suite "$1" "$LOGS/${#SUITES[@]}" &
    PIDS+=("$!")
    SUITES+=("$1")
}

if [ "$MAC" -eq 1 ]; then
    # Each suite is told which library to load. A CYRINX_BULK_CODEC_PATH inherited from the caller
    # would otherwise point the tests at some other build than the one just made.
    CYRINX_BULK_CODEC_PATH="$CODEC_LIBRARY" start_suite scratch/hw20k
    # The garage tests load the research decoder as the codec, so its pilot-fit switch is reachable.
    CYRINX_BULK_CODEC_PATH="$RESEARCH_LIBRARY" CYRINX_CLOCK_CODEC_PATH="$RESEARCH_LIBRARY" \
        CYRINX_MEASURE_PATH="$MEASURE_LIBRARY" start_suite scratch/garage
fi
if [ "$PORTABLE" -eq 1 ]; then
    # The moving-echo receiver builds what it needs; synthetic channels only.
    start_suite scratch/moving
    # The C3-11 bootstrap bearer spike needs no codec library; its tests use synthetic channels only.
    start_suite scratch/spikes/bootstrap_bearer_c3_11
    # Comparison 2 (control frame) builds the C core from this checkout itself; synthetic channels only.
    CYRINX_C2_CORE_PATH='' start_suite scratch/spikes/control_frame_c2
    # The synthetic-channel tester builds an instrumented copy of the C core itself.
    CYRINX_SIM_CORE_PATH='' start_suite scratch/sim
fi

FAILED=()
for i in "${!SUITES[@]}"; do
    wait "${PIDS[$i]}" || FAILED+=("${SUITES[$i]}")
    echo "== ${SUITES[$i]}"
    cat "$LOGS/$i"
done
if [ "${#FAILED[@]}" -ne 0 ]; then
    echo "research suites failed: ${FAILED[*]}" >&2
    exit 1
fi
if [ "$RETAINED" -eq 1 ]; then
    (cd scratch/garage && CYRINX_MEASURE_PATH="$MEASURE_LIBRARY" "$PYTHON" -m pytest -q -rs retained_measure.py)
fi
echo "Research suites passed with no test skipped: ${SUITES[*]}."

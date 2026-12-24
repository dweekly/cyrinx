#!/usr/bin/env bash
# C3-09 and C3-10 gate evidence on this Mac (docs/research/gate-evidence-2026-12-01.md).
# Digital input only: generated frames through the streaming receiver, and the streaming
# transmitter rendering to a discarded buffer. No audio is played or recorded.
#
# Usage: scripts/gate-evidence-mac.sh OUT_DIR
# Writes one JSON per configuration, the console log, machine identity and an xctrace
# Time Profiler trace into OUT_DIR (keep it outside the checkout, e.g. the local archive).
# OUT_DIR must be new or empty: results are kept, never written over. Every measurement runs
# even after one misses its threshold (CYRINX_GATE_MIN_RTF, 4 by default, for the receiver;
# the buffer deadline and real time for the transmitter); the script then exits 1.
set -euo pipefail
out=${1:?usage: gate-evidence-mac.sh OUT_DIR}
if [[ -e "$out" && (! -d "$out" || -n "$(ls -A "$out")") ]]; then
    echo "$out already holds something; name a new directory" >&2
    exit 1
fi
mkdir -p "$out"
out=$(cd "$out" && pwd)
min_rtf=${CYRINX_GATE_MIN_RTF:-4}
missed=()

# Run one measurement, keep its output, and remember it if it failed.
measure() {
    local name=$1
    shift
    if ! "$@" --json "$out/$name.json" 2>&1 | tee -a "$out/console.txt"; then
        missed+=("$name")
    fi
}

cd "$(dirname "$0")/.."
swift build -c release --product cyrinx-stream-rx-bench >/dev/null
swift build -c release --product cyrinx-stream-tx-bench >/dev/null
bin=$(swift build -c release --show-bin-path)
{
    echo "revision $(git rev-parse HEAD)"
    echo "dirty $(git status --porcelain | wc -l | tr -d ' ') paths"
    echo "cpu $(sysctl -n machdep.cpu.brand_string)"
    sw_vers
    swift --version 2>&1 | head -1
    echo "load $(sysctl -n vm.loadavg)"
    pmset -g therm 2>/dev/null || true
} | tee "$out/identity.txt"

for profile in 3 9 12 14; do
    for channels in 1 2; do
        measure "rx-p$profile-${channels}ch" "$bin/cyrinx-stream-rx-bench" --profile "$profile" \
            --channels "$channels" --frames 40 --repeats 10 --min-rtf "$min_rtf"
    done
done
# 1,000-frame continuous replay of one desk profile, memory sampled every 100 frames.
measure rx-soak-p12-1000 "$bin/cyrinx-stream-rx-bench" --profile 12 --channels 1 --frames 1000 \
    --repeats 1 --min-rtf "$min_rtf"
for profile in 3 12; do
    for buffer in 256 512; do
        measure "tx-p$profile-b$buffer" "$bin/cyrinx-stream-tx-bench" --profile "$profile" \
            --buffer "$buffer" --messages 1000 --gate on
    done
done
# CPU trace of one receiver configuration, kept for inspection in Instruments.
xcrun xctrace record --quiet --template 'Time Profiler' --output "$out/rx-p12-1ch.trace" \
    --launch -- "$bin/cyrinx-stream-rx-bench" --profile 12 --channels 1 --frames 40 --repeats 3 \
    >>"$out/console.txt" 2>&1
echo "load after $(sysctl -n vm.loadavg)" | tee -a "$out/identity.txt"
if ((${#missed[@]} > 0)); then
    echo "missed: ${missed[*]}" | tee -a "$out/console.txt" >&2
    exit 1
fi

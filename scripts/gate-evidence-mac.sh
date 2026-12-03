#!/usr/bin/env bash
# C3-09 and C3-10 gate evidence on this Mac (docs/research/gate-evidence-2026-12-01.md).
# Digital input only: generated frames through the streaming receiver, and the streaming
# transmitter rendering to a discarded buffer. No audio is played or recorded.
#
# Usage: scripts/gate-evidence-mac.sh OUT_DIR
# Writes one JSON per configuration, the console log, machine identity and an xctrace
# Time Profiler trace into OUT_DIR (keep it outside the checkout, e.g. the local archive).
set -euo pipefail
out=${1:?usage: gate-evidence-mac.sh OUT_DIR}
mkdir -p "$out"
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
        "$bin/cyrinx-stream-rx-bench" --profile "$profile" --channels "$channels" --frames 40 --repeats 10 \
            --json "$out/rx-p$profile-${channels}ch.json" | tee -a "$out/console.txt"
    done
done
# 1,000-frame continuous replay of one desk profile, memory sampled every 100 frames.
"$bin/cyrinx-stream-rx-bench" --profile 12 --channels 1 --frames 1000 --repeats 1 \
    --json "$out/rx-soak-p12-1000.json" | tee -a "$out/console.txt"
for profile in 3 12; do
    for buffer in 256 512; do
        "$bin/cyrinx-stream-tx-bench" --profile "$profile" --buffer "$buffer" --messages 1000 \
            --json "$out/tx-p$profile-b$buffer.json" | tee -a "$out/console.txt"
    done
done
# CPU trace of one receiver configuration, kept for inspection in Instruments.
rm -rf "$out/rx-p12-1ch.trace"
xcrun xctrace record --quiet --template 'Time Profiler' --output "$out/rx-p12-1ch.trace" \
    --launch -- "$bin/cyrinx-stream-rx-bench" --profile 12 --channels 1 --frames 40 --repeats 3 \
    >>"$out/console.txt" 2>&1
echo "load after $(sysctl -n vm.loadavg)" | tee -a "$out/identity.txt"

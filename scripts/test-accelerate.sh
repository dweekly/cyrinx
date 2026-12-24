#!/usr/bin/env bash
# Validate the Apple vDSP/Accelerate FFT backend of the bulk-PHY codec against
# the same golden vectors as the portable KISS default (docs/PUBLICATION.md 1.6).
# KISS is the CI default (portable and Android-capable; JNI remains pending);
# this script
# exercises the Accelerate backend, which must produce identical decode results.
# Arguments are passed on to the build (CI passes optimization flags).
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
flags=(-Xcc -DCYRINX_FFT_ACCELERATE -Xlinker -framework -Xlinker Accelerate "$@")
# Building only the test product leaves out the example programs.
swift build --product cyrinxPackageTests "${flags[@]}"
exec swift test --skip-build "${flags[@]}" \
  --filter "CyrinxBulkTXTests|CyrinxBulkPHYTests|CyrinxGoldenVectorTests|CyrinxScrambledGoldenTests|CyrinxScrambledBatchTests|CyrinxScramblerPeakTests|ReleasedWaveformTests|CyrinxDeskReceiverTests|CyrinxStreamTXWaveformTests"

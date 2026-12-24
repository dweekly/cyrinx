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

# Package.swift lists the test files this covers as `transformTests` and compiles only those.
export CYRINX_TEST_FILES=transform
files="$(sed -n '/^let transformTests = \[/,/^\]/s/.*"\(.*\.swift\)".*/Tests\/CyrinxTests\/\1/p' Package.swift)"
[ -n "$files" ] || { echo "Package.swift lists no transform tests" >&2; exit 1; }
# One @Test is one test, and one `func test` in the older XCTest files.
expected="$(for file in $files; do cat "$file"; done | grep -c '@Test')"
expected_xctest="$(for file in $files; do
  if grep -qx 'import XCTest' "$file"; then cat "$file"; fi
done | grep -cE '^ *func test')"

log="$(mktemp "${TMPDIR:-/tmp}/cyrinx-accelerate.XXXXXX")"
trap 'rm -f "$log"' EXIT
flags=(-Xcc -DCYRINX_FFT_ACCELERATE -Xlinker -framework -Xlinker Accelerate
  --build-path .build/accelerate "$@")
# Building only the test product leaves out the example programs.
swift build --product cyrinxPackageTests "${flags[@]}"
swift test --skip-build "${flags[@]}" 2>&1 | tee "$log"
if ! grep -q "Test run with $expected tests" "$log" ||
  ! grep -q "Executed $expected_xctest tests, with 0 failures" "$log"; then
  echo "expected $expected Swift Testing and $expected_xctest XCTest tests to run and pass" >&2
  exit 1
fi

#!/usr/bin/env bash
# Cells G to J of docs/research/cold-start-matrix-2026-12-02.md: the live link with its control
# messages on the MFSK control bearer, from cold. One progress line block per attempt to $2.
#   cold_start_mfsk.sh BLOCK LOG MAC_TOOL
set -u
block="$1"
log="$2"
tool="$3"
here="$(cd "$(dirname "$0")" && pwd)"
py=/Users/dew/dev/cyrinx/.venv/bin/python
run() {
    local label="$1"; shift
    local started
    started="$(date +%H:%M:%S)"
    local out
    out="$("$py" "$here/cold_start.py" --label "$block-$label" --bearer mfsk --mac-tool "$tool" "$@" 2>&1)"
    local code=$?
    {
        echo "== $block-$label start=$started end=$(date +%H:%M:%S) exit=$code"
        printf '%s\n' "$out" | tail -6
    } >> "$log"
}
for i in 1 2 3 4 5; do
    run "G$i" --pair mac-pixel --geometry 2
    run "H$i" --pair mac-moto --geometry 2
    run "I$i" --pair mac-pixel --geometry 1
    run "J$i" --pair mac-moto --geometry 1
done
echo "== $block done $(date +%H:%M:%S)" >> "$log"

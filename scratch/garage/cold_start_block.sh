#!/usr/bin/env bash
# One block of the cold-start scoreboard: cells A to F of docs/research/cold-start-matrix-2026-12-02.md,
# five attempts each, round-robin across pairs within a volume. Every attempt runs whatever its
# outcome; one progress line per attempt goes to the log named by $2.
#   cold_start_block.sh BLOCK LOG [found|lower|both]   e.g. cold_start_block.sh b1 /tmp/coldstart-b1.log
set -u
block="$1"
log="$2"
part="${3:-both}"
here="$(cd "$(dirname "$0")" && pwd)"
py=/Users/dew/dev/cyrinx/.venv/bin/python
run() {
    local label="$1"; shift
    local started
    started="$(date +%H:%M:%S)"
    local out
    out="$("$py" "$here/cold_start.py" --label "$block-$label" "$@" 2>&1)"
    local code=$?
    {
        echo "== $block-$label start=$started end=$(date +%H:%M:%S) exit=$code"
        printf '%s\n' "$out" | tail -6
    } >> "$log"
}
[ "$part" != lower ] && for i in 1 2 3 4 5; do
    run "A$i" --pair mac-pixel
    run "B$i" --pair mac-moto
    run "C$i" --pair pixel-moto
done
[ "$part" != found ] && for i in 1 2 3 4 5; do
    run "D$i" --pair mac-pixel --mac-volume 50 --phone-volume pixel=13
    run "E$i" --pair mac-moto --mac-volume 50 --phone-volume moto=8
    run "F$i" --pair pixel-moto --phone-volume pixel=13 --phone-volume moto=8
done
echo "== $block done $(date +%H:%M:%S)" >> "$log"

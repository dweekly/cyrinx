# C3-11 bootstrap bearer spike

## In plain English

An offline comparison of the two candidate waveforms for Cyrinx's slow,
sturdy "find each other and agree on settings" messages: the legacy chirp
bearer (D-CSS) and the error-corrected multi-tone floor (MFSK). Messages are
pushed through simulated rooms and through desk rooms recorded on 2026-11-10
and -11, then through each candidate's receiver in arbitrary chunk sizes. No
hardware is used. The write-up is
[docs/spikes/c3-11-bootstrap-bearer-20261130.md](../../../docs/spikes/c3-11-bootstrap-bearer-20261130.md).

Result: neither met the preregistered bar; the MFSK floor is selected as the
conservative incumbent.

## Files

| File | What it is |
|---|---|
| `preregistration.json` | The frozen contract: hypothesis, waveforms, channels, metric, bar, decision rule, stop condition |
| `dcss.py` | NumPy port of the legacy D-CSS transmitter and streaming receiver from the Swift source |
| `mfsk_stream.py` | Streaming detector and length-class decoding around the unchanged `scratch/hw20k/mfsk.py` |
| `spike.py` | Channels, trial streams, campaign, aggregation and the decision rule (`smoke`, `run`, `report`) |
| `explore_post_hoc.py` | Post hoc, non-deciding symbol-duration and preamble-visibility exploration |
| `test_spike.py` | Deterministic tests; synthetic channels only, run by `scripts/test-research.sh` |
| `results/` | Retained outputs of the deciding run (see below) |

## Documents

- [Results tables](results/REPORT.md): generated per-cell delivery, genie-timing counts, airtime to 99% delivery, net control goodput and false-acquisition tables for the deciding run. (updated 2026-11-30; update when: the campaign is rerun)
- [Run 2 results tables (superseded)](results/superseded/20261201T075522Z/REPORT.md): the same generated tables for run 2, before the harness defects listed in the run log were fixed. (updated 2026-11-30; update when: never; kept as the record of run 2)
- [Run log](results/RUNS.md): every campaign run, what changed between runs, and observations made during harness development before the deciding run. (updated 2026-11-30; update when: the campaign is rerun or a harness defect is found)

## Results directory

- `manifest.json`: code and input SHA-256s, environment, wall time, stop reason.
- `cell_list.json`: the exact cells the run scheduled, so `spike.py report` needs no raw captures.
- `superseded/<utc>/`: earlier runs, moved aside when a new run is published.
- `trials.jsonl.gz`: one row per trial and configuration (22,800 rows), with seed, clock offset, delivery, genie-timing result and latency.
- `cells.json`, `decision.json`: per-cell aggregates and the decision with each constraint.
- `chunk_invariance.json`, `false_acquisition.json`: the E4 and E2 inputs.
- `failures/<config>.jsonl.gz`: every failed trial with the seed that regenerates its stream.
- `post_hoc_exploration.json`: output of `explore_post_hoc.py`.

## Running

```sh
../../../.venv/bin/python -m pytest -q
../../../.venv/bin/python spike.py smoke
../../../.venv/bin/python spike.py run --workers 14   # needs ~/dev/cyrinx-artifacts/garage
```

`spike.py run` reads the retained crosscal, selfcal and ladder captures from
`~/dev/cyrinx-artifacts/garage` (or `$CYRINX_GARAGE_ARTIFACTS`), read-only, and
caches the deconvolved responses in `/tmp/cyrinx-c3-11-channels.npz`.

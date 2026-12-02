# C3-11 bootstrap bearer spike

## In plain English

An offline comparison of the two candidate waveforms for Cyrinx's slow,
sturdy "find each other and agree on settings" messages: the legacy chirp
bearer (D-CSS) and the error-corrected multi-tone floor (MFSK). Messages are
pushed through simulated rooms and through desk rooms recorded on 2026-11-10
and -11, then through each candidate's receiver in arbitrary chunk sizes. No
hardware is used. The write-up is
[docs/spikes/c3-11-bootstrap-bearer-20261130.md](../../../docs/spikes/c3-11-bootstrap-bearer-20261130.md).

Result (run 4, on the harness as merged): neither met the preregistered bar;
the MFSK floor is selected as the conservative incumbent. Run 3 selected the
same; what changed between them is in the run log.

## Files

| File | What it is |
|---|---|
| `preregistration.json` | The frozen contract: hypothesis, waveforms, channels, metric, bar, decision rule, stop condition |
| `dcss.py` | NumPy port of the legacy D-CSS transmitter and streaming receiver from the Swift source |
| `mfsk_stream.py` | Streaming detector and length-class decoding around the unchanged `scratch/hw20k/mfsk.py` |
| `spike.py` | Channels, trial streams, campaign, aggregation and the decision rule (`smoke`, `run`, `report`) |
| `explore_post_hoc.py` | Post hoc, non-deciding symbol-duration and preamble-visibility exploration (`explore_post_hoc.py RUN_DIR`) |
| `compare_runs.py` | Non-deciding comparison of two retained runs, trial by trial |
| `test_spike.py` | Deterministic tests; synthetic channels only, run by `scripts/test-research.sh` |
| `results/` | Retained runs: the deciding run 4, superseded runs and control runs (see below) |

## Documents

- [Run 4 results tables](results/run-20261202T135525Z/REPORT.md): generated per-cell delivery, genie-timing counts, airtime to 99% delivery, net control goodput and false-acquisition tables for the deciding run, made on the harness as merged. (updated 2026-12-02; update when: never; a rerun publishes its own directory)
- [Run 3 results tables (superseded)](results/superseded/20261201T084038Z/REPORT.md): the same generated tables for run 3, made before the clock, interferer, room-tone and corpus defects listed in the run log were fixed; kept as history. (updated 2026-12-01; update when: never; kept as the record of run 3)
- Run 2 results (superseded), packed in `results/superseded/20261201T075522Z.tar.gz`: the same generated tables for run 2, before the harness defects listed in the run log were fixed. (updated 2026-11-30; update when: never; kept as the record of run 2)
- [Run log](results/RUNS.md): every campaign run and control run, what changed between runs and why, deviations from the preregistration, and observations made during harness development before the first run. (updated 2026-12-02; update when: the campaign is rerun or a harness defect is found)

## Results directory

Each run is published as its own directory, `results/run-<stamp>/`; runs 2 and 3,
made before that layout, are under `results/superseded/<utc>/`, and the control
runs made alongside run 4 (platform, worker count, attribution) under
`<commit>-<machine>-<workers>/` directories packed in `results/checks-20261202.tar.gz`. Runs 2 and
the control runs are packed to keep this PR reviewable; `tar -xzf` restores them
unchanged. Each run directory holds the files below, except that run 2 predates
`cell_list.json` (use its archived `REPORT.md`; `spike.py report` cannot
re-derive it) and the control runs have no post hoc output:

- `manifest.json`: code and input SHA-256s, absent inputs, environment, wall time, stop reason.
- `cell_list.json`: the exact cells the run scheduled, so `spike.py report` needs no raw captures.
- `trials.jsonl.gz`: one row per trial and configuration (22,800 rows), with seed, clock offset, delivery, genie-timing result and latency.
- `cells.json`, `decision.json`: per-cell aggregates and the decision with each constraint.
- `chunk_invariance.json`, `false_acquisition.json`: the E4 and E2 inputs.
- `failures/<config>.jsonl.gz`: every failed trial with the seed that regenerates its stream.
- `post_hoc_exploration.json`: output of `explore_post_hoc.py`.

## Running

```sh
../../../.venv/bin/python -m pytest -q
../../../.venv/bin/python spike.py smoke
../../../.venv/bin/python spike.py run --workers 22   # needs ~/dev/cyrinx-artifacts/garage
../../../.venv/bin/python spike.py report --results results/run-20261202T135525Z
```

`spike.py run` reads the retained crosscal, selfcal and the 37 named ladder
captures from `~/dev/cyrinx-artifacts/garage` (or `$CYRINX_GARAGE_ARTIFACTS`),
read-only. It works in `results/staging-<stamp>/`, appending one line per
finished task to `records.jsonl` and printing per-cell progress with beacon
counts and an ETA, so a run in progress can be watched and inspected; when it
finishes, it renames the staging directory to `results/run-<stamp>/`. An
interrupted run is rerun from the start. Run 4 took 532 s on 22 workers on
trogdor.

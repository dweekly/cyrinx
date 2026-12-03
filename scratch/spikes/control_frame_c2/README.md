# Comparison 2: a compact control frame

## In plain English

A simulated comparison of four ways to carry the session engine's short control messages
(beacons, grants, receipts and acknowledgements) through room responses measured at the desk:
a compact OFDM frame under one second, the C control bearer at 240 and 360 ms symbols, a
frequency-hopped variant of it, and the four-second data frame the live link uses today. The
write-up is
[docs/spikes/c2-compact-control-frame-20261202.md](../../../docs/spikes/c2-compact-control-frame-20261202.md).

Result: the compact OFDM frame met the preregistered bar on every scoring link, transaction
and direction; the others did not. Simulated only; the compact frame has not been played over
the air.

## Files

| File | What it is |
|---|---|
| `compact_ofdm.py` | Candidate (a): transmitter and blind receiver |
| `hopped_mfsk.py` | Candidate (c): transmitter and blind receiver |
| `clib_core.py` | ctypes binding to the C core built from this checkout: control encoder and streaming receiver (b), batch codec |
| `bearer.py` | Candidate (d): the live link's frame-bearer envelope in a profile 12 or 14 frame |
| `channels.py` | Development links (C3-11's) and scoring links (estimated from 2026-11-30 ladder frames) |
| `spike.py` | Trials, transactions, false acquisition, report (`run`, `report`) |
| `explore_post_hoc.py` | Post hoc, non-deciding: extra attenuation margin |
| `addendum_matrix.py` | Amendment 1: the compact frame through the device-pair matrix's swept responses |
| `test_c2.py` | Synthetic tests with positive and negative controls, run by `scripts/test-research.sh` |

## Documents

- [Preregistration](PREREGISTRATION.md): question, candidates as built, valid comparisons, development and scoring links and what the split can show, the transaction endpoint and why its deadline and sample size, false-acquisition corpora, recordings that hold a candidate's own waveform, and the stop condition, frozen before the scored run. (updated 2026-12-02; update when: never; an amendment is a new numbered section)
- [Run log](results/RUNS.md): development before the freeze, the scored run, and changes after it. (updated 2026-12-02; update when: the comparison is rerun or a harness defect is found)
- [Scored run 3 tables](results/score-20261203T051533Z/REPORT.md): generated per-message delivery, transaction and false-acquisition tables of the deciding run. (updated 2026-12-02; update when: never; a rerun publishes its own directory)
- [Scored run 2 tables (superseded)](results/superseded/score-20261203T045454Z/REPORT.md): the same tables with the frame-bearer negative scan's blind intervals; kept as history. (updated 2026-12-02; update when: never)
- [Scored run 1 tables (superseded)](results/superseded/score-20261203T032931Z/REPORT.md): the same tables before the frame-bearer negative scan was corrected; kept as history. (updated 2026-12-02; update when: never)
- [Post hoc attenuation margin](results/superseded/score-20261203T032931Z/post_hoc_attenuation.md): generated table of 16-byte delivery at 20, 30 and 40 dB of extra attenuation; not part of the decision. (updated 2026-12-02; update when: never)
- [Matrix addendum tables](results/matrix-addendum-20261203/REPORT.md): generated per-link delivery and per-pair transaction tables of the compact frame through the six device-pair responses swept on 2026-12-02. (updated 2026-12-03; update when: never; a rerun publishes its own directory)

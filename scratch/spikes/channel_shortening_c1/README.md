# Comparison 1: receive-side channel shortening

## In plain English

An offline replay of retained desk recordings asking whether a filter that cancels the room's
late echo before the FFT lets short-guard frames decode, and what it costs against a long
guard. No sound is played. The write-up is
[docs/spikes/c1-channel-shortening-20261202.md](../../../docs/spikes/c1-channel-shortening-20261202.md).

Result (run 5): partly. A filter trained on a known frame seconds earlier in the same
recording rescued Pixel 7a frames at 16 and 21 ms guards, not the Moto G on 2026-11-22 and not
5 ms guards; training from another recording transferred poorly. Below the preregistered bar.

## Files

| File | What it is |
|---|---|
| `teq.py` | Response estimate, shortening filter design (single and multi-microphone), application |
| `arms.py` | The arms: as decoded, own training, earlier probe; the capture clock estimate |
| `corpus.py` | Loads retained screen runs and ladder sessions as frames with their known waveforms |
| `spike.py` | The scored run (`run`) and report (`report`) |
| `dev_explore.py` | Development exploration, refuses anything outside the development split |
| `diag_stationarity.py` | Post hoc, non-deciding: similarity of responses within and between recordings |
| `test_teq.py` | Synthetic tests with positive and negative controls, run by `scripts/test-research.sh` |

## Documents

- [Preregistration](PREREGISTRATION.md): the question, arms and what each is given, the filter family and its parameters, the development and scoring split and what it can show, metrics, endpoints, decision rules, integrity checks and the stop condition, frozen before the scored run. (updated 2026-12-02; update when: never; an amendment is a new numbered section)
- [Run log](results/RUNS.md): development observations before the freeze, each scored run, the defects that superseded runs 1 to 4, and report changes. (updated 2026-12-02; update when: the comparison is rerun or a harness defect is found)
- [Run 5 results tables](results/run-20261203T063017Z/REPORT.md): generated per-session, per-frame, goodput, sensitivity and age tables of the deciding run. (updated 2026-12-02; update when: never; a rerun publishes its own directory)
- [Run 4 results tables (superseded)](results/superseded/run-20261203T042513Z/REPORT.md): the same tables before the third review round's own-training and probe-coverage fixes; kept as history. (updated 2026-12-02; update when: never)
- [Run 3 results tables (superseded)](results/superseded/run-20261203T034302Z/REPORT.md): the same tables before the second review round's clock fixes; kept as history. (updated 2026-12-02; update when: never)
- [Run 2 results tables (superseded)](results/superseded/run-20261203T031622Z/REPORT.md): the same tables before the landing review's fixes; kept as history. (updated 2026-12-02; update when: never)
- [Run 1 results tables (superseded)](results/superseded/run-20261203T030423Z/REPORT.md): the same tables before the capture clock estimate was fixed; kept as history. (updated 2026-12-02; update when: never)

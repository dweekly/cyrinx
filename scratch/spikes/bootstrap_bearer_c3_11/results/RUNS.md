# C3-11 run log

## In plain English

The comparison ran four times as the deciding campaign. Runs 1 and 2 produced
identical results. Code review then found mistakes in the test bench itself
(not in either waveform), which were fixed before run 3. Review while landing
the bench found more, some of which changed what was measured (how the clock
mismatch, the interfering tone and the room noise were simulated, and one
silent room-noise recording left out). Those were fixed and the whole campaign
was rerun as run 4, on the bench exactly as merged. Run 4 is the result; runs
2 and 3 are kept beside it. Run 4 changed some individual messages and a few
headline numbers, but not the choice: neither waveform met the bar, and the
multi-tone MFSK floor is selected. Before any run, while testing the harness on clean
signals, the legacy chirp receiver was seen to miss many messages even with no
noise; that was traced to the legacy code, not the harness, and the receiver
was deliberately left as frozen.

## Freeze

- Preregistration committed in `84e9b7f` at 2026-12-01T07:38:53Z. The
  `frozen_at_utc` value inside the JSON (2026-11-30T23:59:00Z) was typed by
  hand before the commit and is wrong; the commit time is authoritative.
- Harness committed in `eef42d1` before run 1.

## Development observations before run 1

Made with `spike.py smoke`, `test_spike.py` and short diagnostics on the
identity channel and white noise, none of which is a preregistered cell.

- The legacy D-CSS receiver, ported with the Swift constants, found the
  preamble in only some clean-channel streams. Cause: the preamble's normalized
  correlation is at or above the 0.26 coarse gate only within about ±1–2
  samples of the true start (the main peak; the repeated preamble block gives a
  second crossing 508 samples early, whose failed header moves the grid), and
  the coarse scan steps by 8. This is the Swift
  and Kotlin logic (`coarseStart += 8`, `syncThreshold * 0.5`). The receiver was
  not changed; the preregistered genie-timing diagnostic separates this from
  demodulation. The tests now build their clean D-CSS streams on the coarse
  grid and pin the property in
  `test_legacy_preamble_main_lobe_is_narrower_than_the_coarse_step`.
- In the shipping 18.5–23.5 kHz band the legacy D-CSS demodulator lost
  beacons in white noise at 15 dB with genie timing; neighbouring one-sample
  shifts correlate at about 0.9 in magnitude at that carrier. Not changed.

## Run 1

- Code at `eef42d1`. 7,600 trials, 69 chunk-invariance trials, 144
  false-acquisition segments, 220 s on 14 workers.
- Decision: MFSK floor, step 4.
- Checked for harness defects after the run, none found:
  - MFSK fails every measured phone-to-Mac cell even with genie timing. A
    noise-free pass of a beacon through the run1 phone-to-Mac response gives a
    20% tone-decision error rate, beyond RS(15,11); the channel, not the
    harness.
  - MFSK fails the evening and after-level-drop Mac-to-phone rooms in
    streaming but not with genie timing: the true chirp's correlation peak is
    0.15–0.19, under the preregistered 0.20 threshold.
  - Four D-CSS chunk-invariance trials differ from whole-buffer ingest. A
    receiver forced to rescan from sample 0 on every call, as the Swift code
    does, reproduces the same chunked deliveries, so the difference is the
    legacy grid realignment after buffer drops and trims, not the port's
    resumed scan. A test now checks resumed against full rescan.

## Run 2 (superseded, kept in `superseded/20261201T075522Z.tar.gz`)

- Code at `888f563`, which compresses `trials.jsonl` and the failure lists with
  gzip and adds the rescan-equivalence test; no change to any decision path.
- Rows (excluding per-trial wall time), deliveries, chunk-invariance records,
  false-acquisition counts and `decision.json` are identical to run 1.
- 7,600 trials; 204 s on 14 workers.
- `explore_post_hoc.py` was written and run after this result was known. Its
  output is labelled post hoc and non-deciding.

## Harness defects found in code review (PR #131), fixed before run 3

Round 1 (`0dd3de9`):

- Frame positions in the received stream used the requested clock ratio, not
  the ratio `scipy.signal.resample` realizes after rounding the length, so the
  genie start could be one sample off.
- The D-CSS genie-timing diagnostic decoded the header only at offset 0; the
  receiver searches ±32 samples. It now shares the receiver's header and body
  path and bypasses only the preamble search. This undercounted D-CSS genie
  successes in run 2.
- False-acquisition corpora restarted the receiver every 360 s; one receiver
  now runs through each whole corpus.
- The MFSK wrapper waited for one sample beyond the frame before decoding.
- D-CSS lock counts depended on chunking (a waiting lock was recounted).
- Missing evidence could have passed the bar; the six-hour stop condition was
  not enforced; a rerun overwrote the previous run; reports needed the raw
  captures; unreachable cells wrote `Infinity` into JSON; the median took the
  upper middle value; worst-cell ties depended on arrival order.

Round 2 (`412f717`): completeness is checked against the scheduled trial and
chunk-check identities and the retained inventory (371 bulk arrays, 6,423.8 s);
unobserved constraints are reported as untested; the deadline stops at expiry
and keeps finished work; lock counts follow acquisition attempts; the post hoc
output moves aside with its run. The reviewer's second round ended in an
escalation (merge as non-deciding research, or require a verified run first);
see PR #131.

## Run 3 (superseded, kept under `superseded/20261201T084038Z/`)

Superseded by run 4: it was not a run of the harness as merged, and four of
the defects fixed afterwards change what it measured (see below).

- Code at `412f717`. 7,600 trials, 69 chunk-invariance checks, 12 continuous
  false-acquisition corpus runs; no missing evidence, no stop reason; about
  4 min on 14 workers. A second identical run to a scratch directory gave the
  same rows.
- Against run 2: no trial's delivery outcome, delivery count or wrong-payload
  count changed. D-CSS genie-timing successes rose (in-band 228 trials,
  legacy band 43), all in synthetic and AWGN cells; every measured cell stays
  at zero. MFSK beacon median G99 is reported as 10.8 bit/s (run 2's report
  printed the upper middle value, 13.0).
- Decision unchanged: MFSK floor, step 4.
- `explore_post_hoc.py` rerun; output identical to run 2's.

## Harness defects found while landing PR #131, fixed before run 4

Landing rounds on `d6461ab` and `eed203b` (fixed in `eed203b`, `58f21b8`):

- Clock offsets were realized only to the nearest whole sample of each
  stream's length (`round(len * (1 + ppm/1e6))`), so the realized offset
  differed from the cell's by up to about 7 ppm, and differently for the two
  candidates' streams. Changes measurements.
- The MFSK detector could read FFT roundoff in a digitally silent window as a
  correlation (one read 0.89). Changes measurements.
- Coverage was not checked against the nine frozen links; a timed-out run
  could lose observed failures. Reporting only.

Landing rounds on `58f21b8` and later (fixed in `a67dd49` to `891a662`; the
harness as merged in `adb7019` is byte-identical to `891a662` in every file
the manifest hashes):

- The interfering tone was generated on the nominal clock, not the
  receiver's. Changes measurements.
- The retained room-tone corpus dropped the after-level-drop session's
  all-zero `phone_to_mac_tone` (`np.any` instead of a size check), so it held
  15 arrays, not the 16 that "every non-empty retained room-tone array" in the
  preregistration requires. Changes the false-acquisition input.
- The retained room tone was added after the clock resampling, so frame and
  room noise were on different clocks; the preregistration resamples the
  received segment. Changes measurements. (Synthetic white noise is still added
  after resampling, as receiver noise.)
- The bulk-OFDM corpus took every `ladder-*.npz` present in the archive; it is
  now pinned to the 37 recordings that existed at the preregistration commit,
  in the same order. No change for this archive.
- Reporting and robustness: per-constraint coverage judged against the frozen
  links; a missing input file gives an incomplete run instead of a crash; a
  report is derived from the inputs its run recorded, not from the machine
  re-deriving it; a task finished by the deadline is always recorded; each run
  is published by renaming its staging directory to `run-<stamp>/`, never over
  an earlier run. A resume option was added and then removed on review: an
  interrupted run is rerun from the start (it takes about nine minutes).

## Run 4 (the result, `run-20261202T135525Z/`)

- Code at `891a662` (identical harness files at the merge `adb7019`). Machine
  trogdor: Linux 6.8 x86_64, glibc 2.39, Python 3.12.3, NumPy 2.5.4, SciPy
  1.18.1 in a project virtual environment; 22 worker processes,
  `OPENBLAS_NUM_THREADS=OMP_NUM_THREADS=1`, `nice 10`; 532 s wall. Master seed
  2026113011 and the preregistered per-trial seed derivation, unchanged.
  Inputs: the same 43 retained files, with the same SHA-256 as run 3's
  manifest.
- 7,600 trials (22,800 decodes), 69 chunk-invariance checks, 12 continuous
  false-acquisition corpus runs; no missing evidence, no stop reason.
- Decision: MFSK floor, step 4, as in run 3. No configuration meets E1.
- Against run 3: required-cell beacons delivered changed from 18, 259 and
  1310 of 3000 to 26, 239 and 1305 (D-CSS legacy band, D-CSS 2–15 kHz, MFSK);
  D-CSS 2–15 kHz is now chunk-invariant (E4 passes; 0 of 23 checks differ,
  was 3), the legacy band still is not (1 of 23 differ); D-CSS legacy-band
  p99 latency 900 → 697 ms (still fails E3); MFSK p99 latency 72.9 → 73.9 ms;
  MFSK required cells with beacon B99 ≤ 5 s unchanged at 8 of 30; room tone
  128 s unique from 16 arrays (was 120 s from 15); every false-acquisition
  count still zero. Trial rows changed in some field (legacy band, 2–15 kHz,
  MFSK): 277, 538 and 876 of 7,600; delivery outcomes changed: 43, 179 and
  96; four
  chunk-invariance records changed their deliveries, three of them their
  pass flag. Compare with
  `compare_runs.py results/superseded/20261201T084038Z results/run-20261202T135525Z`.
- `explore_post_hoc.py results/run-20261202T135525Z` rerun; output byte-identical
  to run 3's (it applies no clock offset).

### Checks run alongside run 4 (`checks-20261202.tar.gz`, non-deciding)

All on trogdor, same inputs and environment unless noted; each is a full
campaign. Kept, packed as `checks/<directory>/` in the tarball (`tar -xzf
checks-20261202.tar.gz`), so that the attributions below can be re-derived
with `compare_runs.py`.

| Directory | Harness | Purpose | Result |
|---|---|---|---|
| `412f717-trogdor-22w` | run 3's code | platform | trial rows, chunk checks and false acquisition identical to run 3 (macOS arm64): no platform effect |
| `58f21b8-trogdor-22w` | before this landing's last four measurement fixes | attribution | against run 3: every D-CSS delivery-outcome change (179 in 2–15 kHz, 43 legacy band), 60 MFSK delivery-outcome changes (795 MFSK rows changed in some field, mostly latency and start error), E4 and both E3 changes; so these come from the `eed203b` fixes (exact clock offset, silent-window detection) |
| `aacf30e-trogdor-22w` | interferer clock and 16 arrays fixed | attribution; default BLAS threads | against `58f21b8`: 9 MFSK delivery outcomes change, all in the 7.3 kHz interferer cell (beacons 73 → 69 of 100; all three classes 130 → 127 of 180), and 19 D-CSS 2–15 kHz genie-timing results; the 16th room-tone array changes no false-acquisition total |
| `8d8ee66-trogdor-22w`, `ae0b891-trogdor-22w`, `fb15ba0-trogdor-22w` | intermediate run-machinery commits | thread count, publication changes | identical rows to `aacf30e` (1 BLAS thread against the default) |
| `fb15ba0-trogdor-6w`, `891a662-trogdor-6w` | as their 22-worker runs | worker count | identical rows, chunk checks and false acquisition to the 22-worker run of the same commit |
| (run 4 itself) | room tone resampled with the frame | attribution | against `fb15ba0`: 31 MFSK delivery outcomes change, all in measured Mac-to-phone and back-to-back cells (required-cell MFSK beacons 1300 → 1305); 100 MFSK rows change in some field, 74 of them in genie timing; no D-CSS row changes |

Two further runs were interrupted on purpose while testing the since-removed
resume option and are not retained; neither reached a decision.

### Deviations from the preregistration

- Run 1's rows, chunk checks and false-acquisition records were not
  retained: run 2 replaced them in the working tree before anything was
  committed, so the preregistration's "every run is retained" does not hold
  for run 1. What survives is this log's account of it and its code
  (`eef42d1`); the statement that runs 1 and 2 gave identical rows cannot be
  re-checked from retained files.
- The retained artifacts now live in one directory per run
  (`run-<stamp>/`) rather than directly under `results/`; their content is
  the list in `artifacts_retained`.
- None in the hypothesis, candidates, channels, cells, metrics, thresholds,
  decision rule, seeds or stop condition. The room-tone, interferer, clock and
  ladder fixes bring the harness to what the preregistration states.

### Harness defect found after run 4 (2026-12-24)

The measured channels were cut 5 ms before their strongest arrival
(`acquire.PRE_TAP_MS`). In three of the five Mac-to-phone channels an arrival 8.6
to 9.1 ms earlier, 0.78 to 1.3 times as strong, was therefore missing from every
run logged above. None of the four phone-to-Mac channels showed one. The harness
now keeps 50 ms (`acquire.CHANNEL_PRE_TAP_MS`), so a rerun will not reproduce run
4's measured Mac-to-phone rows. Comparison 2 used the same channels for development; its
scoring channels are estimated separately, with about 21 ms kept before the main
tap.

**Rerun, `run-20261224T075353Z`** (commit `6a06b6c`, 12 workers, Apple M4 Mac,
296 s): **the decision does not change.** MFSK is selected at step 4 again and
every E1 to E5 outcome is the same.
One retained value was edited by hand after the run: `host` in `manifest.json`
reads `mac-m4` in place of the machine's network name. The post hoc exploration
was not run, so there is no `post_hoc_exploration.json`.

No required cell went from pass to fail. One went from fail to pass: MFSK in
`measured-rotated-run1-m2p-att0`, where the 99% beacon time went from 6.15 to
4.92 s against a limit of 5 s, so it only just passes. MFSK passes 9 of 30
required cells against 8. Its beacons over all required cells went from 1305 to
1284 of 3000, with changes in both directions: at 2.5 ft, run 2 at 20 dB
attenuation went from 2 to 50 of 100, while run 1 at 0 dB went from 69 to 52. No
D-CSS trial changed, no synthetic cell changed, and false acquisitions stayed at
zero.

The changes have two causes, separated afterwards on the same Mac. Rerunning the
old 5 ms window there matched all 5,060 of run 4's MFSK trials in the measured
cells, so none of this is a platform effect. The longer window also starts each
frame 2,160 samples (45 ms) later against the same noise and chunk boundaries.
Padding the old channels with 45 ms of silence reproduces the changes at
`rotated-run1` (77 to 81 and 64 to 53) and in the phone-to-Mac cell, so **the
one cell that went from fail to pass owes it to that shift, not to recovered
sound**. It does not reproduce the 2.5 ft changes (69 to 67 and 2 to 1 with
silence; 52 and 50 with the restored sound), which do come from the arrivals the
crop had removed.

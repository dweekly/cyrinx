# C3-11 run log

## In plain English

The comparison ran twice and produced identical results; the second run's
files are the ones kept. Before either run, while testing the harness on clean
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
  samples of the true start, and the coarse scan steps by 8. This is the Swift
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

## Run 2 (retained)

- Code at the commit that compresses `trials.jsonl` and the failure lists with
  gzip and adds the rescan-equivalence test; no change to any decision path.
- Rows (excluding per-trial wall time), deliveries, chunk-invariance records,
  false-acquisition counts and `decision.json` are identical to run 1.
- 7,600 trials; 204 s on 14 workers.

## After run 2

- `explore_post_hoc.py` was written and run after the result was known. Its
  output is labelled post hoc and non-deciding.

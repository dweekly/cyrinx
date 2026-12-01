# C3-11 run log

## In plain English

The comparison ran three times. The first two produced identical results. Code
review then found mistakes in the test bench itself (not in either waveform),
which were fixed before a third run; that third run is the one kept, the second
is kept beside it, and no message that was delivered or lost changed between
them. Before any run, while testing the harness on clean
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

## Run 2 (superseded, kept under `superseded/20261201T075522Z/`)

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

## Run 3 (retained)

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

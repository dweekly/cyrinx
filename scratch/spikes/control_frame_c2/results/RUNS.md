# Comparison 2 run log

## Development before the freeze

- Candidates built and checked on synthetic channels (`test_c2.py`). Two defects were found
  and fixed in the compact OFDM candidate before any measured channel was used: QPSK mapping
  of `uint8` bits wrapped (the NEGATIVE_FINDINGS entry 12 defect, now pinned by
  `test_qpsk_mapping_is_signed`), and with two identical training symbols the noise estimate
  was near zero on a clean channel, so clipping distortion produced confident wrong decisions;
  the per-bin noise is now floored 25 dB under the bin's channel power.
- One development run on the nine C3-11 links, 20 trials per cell, no false-acquisition corpus
  (`spike.py run --split dev --trials 20 --no-fa`, 2026-12-03T03:16Z; kept out of the
  repository as a development artifact). Per message, 0 dB: compact OFDM delivered 20/20 on
  every link at 16 bytes and 18 to 20 of 20 at 64 bytes; C MFSK at 240 ms 2 to 10 of 20 on the
  phone-to-Mac links and 20/20 on most Mac-to-phone links; at 360 ms 10 to 20 of 20 phone to
  Mac; hopped MFSK 4 to 15 of 20 phone to Mac at 16 bytes and 0 to 7 at 64 bytes; the frame
  bearer 20/20 phone to Mac and 0 to 17 of 20 Mac to phone. No candidate's parameters were
  changed after this run.
- The scoring links' responses were estimated and inspected for fit SNR, gain and decay only
  (no candidate run on them); the Pixel phone-to-Mac estimate showed a 350 ms "decay" that was
  least-squares noise in the late taps, which is why `channels.denoise` cuts each estimate at
  its own noise floor. The development links (sweep deconvolutions) are used as C3-11 used them.
- The transaction scorer was changed before the freeze to charge a sequence that runs past
  20 s as failed instead of dropping it when the trial pool runs out.

## Freeze

- Preregistration and harness committed in `991ecb4` (branch `research/c2-control-frame`,
  parent `origin/main`), before the scored run.

## Scored run 1 (superseded, kept in `superseded/score-20261203T032931Z/`)

- Code identical to `991ecb4` (harness hashes in `manifest.json`), macOS (M4), 10 worker
  processes, niced, 13 minutes including the false-acquisition corpora, so it ran locally
  rather than on trogdor.
- 4,800 trial tasks x 5 candidates; 24 false-acquisition tasks. No stop condition met, no
  missing input.
- Result: compact OFDM met the preregistered bar in every cell; the other candidates did not.
- Sanity check against a recording: the frame bearer's 0 of 300 on the Pixel's downlink with
  microphone 0 agrees with the retained 2026-11-30 ladder recording at that placement, where
  microphone 0 alone recovered none of profile 12's geometry.

## After the scored run

- `channels.py` now loads the C3-11 harness under its own module name instead of putting
  C3-11's directory first on `sys.path`. With the old arrangement a worker process that
  imported this spike's `spike` module by name got C3-11's (`explore_post_hoc.py` failed on
  it). The scored run was not affected: its trials ran from the script's own module
  (`__main__`), and its false-acquisition tasks were meant to import C3-11's module and did.
  No trial's code path changed.
- `explore_post_hoc.py` (not deciding): 16-byte messages at 20, 30 and 40 dB of extra
  attenuation on the scoring links, 60 trials per cell; output
  `score-20261203T032931Z/post_hoc_attenuation.md`.

## Landing review and scored run 2 (superseded, kept in `superseded/score-20261203T045454Z/`)

- Codex review (`--base main`, on `f055a5d`), verdict FIX; receipt
  `~/.claude/codex-reviews/dweekly-cyrinx__research-c2-control-frame__f055a5d.md`.
- Changed what was measured, so run 1 is superseded: the frame bearer's negative-audio scan
  stepped by half its window (2.48 s for profile 12) instead of half a frame (1.98 s) as
  preregistered, and could step over a frame. Fixed in `2602137` (`bearer_scan`, regression
  test `test_bearer_scan_finds_a_frame_between_window_starts`).
- Also fixed there: a scored run refuses an incomplete false-acquisition corpus and records its
  files' SHA-256; transaction medians and 90th percentiles are empirical order statistics and a
  censored value prints as `>20` (run 1's report printed `nan` where it interpolated between two
  censored values), and `summary.json` writes such values as null; the research gate always builds
  this checkout's C core for this suite.
- Run 2: code at `2602137`, macOS (M4), 10 workers, niced, 13 minutes. All 24,000 trial outcomes
  are identical to run 1's; the frame bearer again delivered nothing from negative audio.
- Documentation findings fixed in the write-up and the negative finding: transmissions against
  deliveries, the claim limited to the two slot sizes sent, the hopped variant's two Pixel
  counts and the cells that moved at 10 dB, the Moto difference not attributed to the tail, and
  what the 10 s target is.

## Second review and scored run 3 (`score-20261203T051533Z/`, the result)

- Codex review at `88f8a67` (needed for the merge gate's receipt at the head), verdict ESCALATE;
  receipt and brief `~/.claude/codex-reviews/dweekly-cyrinx__research-c2-control-frame__88f8a67*`.
  The decision it asks for: test every start position in the negative audio, or report only the
  starts sampled. Its recommended course, taken here: amend the scan and repeat the run.
- Changed what was measured: run 2's bearer windows (one frame plus 1 s, every half frame) did
  not hold a frame starting 1.25 s into silence. Amendment, in `f6e8c67`: windows of one frame plus
  one stride plus 1 s at the preregistered stride, plus an end-aligned last window; regression
  test at offsets 0, 1.25, 2.2 and 3.7 s. Also there: a scored run refuses a corpus whose array
  count or bulk duration falls short (the file check alone missed a truncated archive), and a
  standalone run builds the codec it uses to rebuild the scoring links' reference frames.
- Run 3: code at `f6e8c67`, macOS (M4), 10 workers, niced, 17 minutes. All 24,000 trial outcomes
  identical to runs 1 and 2; no false delivery from any candidate. Not reviewed again: the
  wrapper waits for David's decision on the escalation.

## Addendum run on the device-pair matrix (`matrix-addendum-20261203/`)

- Preregistered as amendment 1 in `a682530` before the run; code at that commit, macOS (M4),
  10 workers, 36 s. Compact OFDM only, unchanged.
- Inputs: the matrix round's six receiver recordings, the three transmit archives and
  `record.json`, by SHA-256 in `manifest.json`.
- Result: 7,198 of 7,200 messages delivered (Pixel to Mac, 64 bytes at 10 dB: 298 of 300); every
  transaction cell 150 of 150 within 10 s. Not reviewed before landing beyond the pull request's
  review.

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

## Scored run (`score-20261203T032931Z/`)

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

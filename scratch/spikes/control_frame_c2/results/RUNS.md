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

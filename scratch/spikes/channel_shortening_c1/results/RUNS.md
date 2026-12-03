# Comparison 1 run log

## Development observations before the freeze (development split only)

Made with `dev_explore.py` on `scrambler-air-20261130-a` and the two 2026-11-10 17:42 and
17:47 ladder sessions; nothing from the scoring split was decoded or filtered.

- A filter designed from the exact synthetic channel needs tens of thousands of taps, most of
  them at negative delay, when the room's late energy is comparable to its direct path: with a
  white-Gaussian 120 ms tail at a direct-to-reverberant ratio of -3 dB, 4,096 and 16,384 taps
  decoded 0 of 75 blocks of a profile-2 frame and 65,536 taps decoded 71 of 75
  (`test_teq.py` keeps a milder room). The filter length was therefore fixed at 65,536 taps
  for both arms, and shorter lengths are a sensitivity factor.
- Earlier probe on `scrambler-air-20261130-a`, training on the first frame, clock offset from
  frame spacing (+8.00 ppm Moto, +30.31 ppm Pixel, matching the Codex analysis's 8 and 30):
  Moto 72 to 75 of 75 on every other frame, Pixel 66 to 75 of 75 with the two microphones
  combined by the filter. Without the clock offset applied to the probe the Pixel recovered
  nothing; the decoder's own clock estimate from an unfiltered frame (44 to 56 ppm on the
  Pixel, coherence 0.42 to 0.48) was not usable for this.
- Own training on the same frames: none of the Pixel's frames decoded at any setting tried;
  the Moto reached 25 to 46 of 75 on one or two frames with tails of 8,000 to 14,000 samples,
  and nothing with tails of 4,800 or less. Settings tried: precursor 300 or 800, tail 2,400 to
  14,000, ridge 1e-4 to 3e-1, lam 1e-3 to 1e-1, target 1 or 200.
- On the 2026-11-10 development ladder sessions (Pixel, microphone 0): earlier probe
  (frame 0 of the cell trained, frame 1 tested) recovered 24/24 (16 ms guard, downlink),
  21/21 (43 ms, downlink), 17/17 (16 ms, uplink) and 16/16 (43 ms, uplink), where the decoder
  as it is recovered 0 in each. Own training recovered 12/24 and 0/24 downlink at 16 ms and
  nothing uplink. Filtering a 171 ms-guard frame that already decoded reduced it (uplink 11/11
  to 4/11): the filter is for short guards only.

## Freeze

- Preregistration committed in `f0115d1`; scoring driver committed in `eed9755`, after a smoke
  run on the development split only.

## Run 1 (superseded, kept in `superseded/run-20261203T030423Z/`)

- Code at `eed9755`, macOS (M4), 18 min.
- Integrity: S1 (both directions) excluded by the preregistered check. The `chirpguard341ms`
  sessions were sent with a 341 ms post-chirp guard that the checkout's encoder does not
  produce, so the rebuilt waveform does not match the recording (own-training fit 0.6 to
  2.6 dB on 9 of 16 frames). S2 and S3 passed.
- Superseded because a harness defect changed what A2 measured. `arms.capture_ppm` measures a
  capture's clock offset from the spacing of two frames' received known prefixes; its residual
  search covered only +/-400 samples, but each frame's window is cut at its own strongest chirp
  arrival, and on the Pixel two frames of one capture locked on arrivals about 414 samples apart
  (a strong reflection, as the Codex analysis of 2026-11-30 also saw). The estimate then came
  out wrong (0 ppm, or about -2,468 ppm) for those captures, the probe's known waveform was put on
  the wrong clock, and the probe fit was about 0.6 dB instead of about 23 dB. This hit the
  primary A2 result for some captures and most of the age analysis (every cross-session row of
  run 1 is 0 for this reason, not because the room changed). Run 1 also first compared known
  prefixes exactly; the transmitter's clip makes them differ slightly between frames, so the
  comparison now uses a correlation coefficient of at least 0.99. Fixed with a regression test
  (`test_capture_ppm_from_frame_spacing`, windows cut 450 and -700 samples apart).
- While fixing it the ladder loader was changed to take each frame's transmitted samples and
  airtime from the encoder rather than the geometry, with a check that the rebuilt frames tile
  the transmission; on every session used the two agree, so this changes no row.

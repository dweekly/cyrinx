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

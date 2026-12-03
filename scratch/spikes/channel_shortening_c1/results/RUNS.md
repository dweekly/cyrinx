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

## Run 2 (superseded, kept in `superseded/run-20261203T031622Z/`)

- Code at `d8644d4`, macOS (M4), niced, about 25 min. Same inputs as run 1 by SHA-256
  (`inputs.json`). S1 excluded again by the integrity check.
- Against run 1: the A2 primary result of the S2 evening 21 ms frame changed from 0 to 58 of
  58 and the S3 results now exist with the correct clock; pooled A2 went from 1,092 to 1,150 of
  2,328. Probe fits in the age analysis are now 14 to 24 dB (except the two invalid 341 ms-guard
  probes) and the cross-session rows are still 0.
- After the run, `report` was changed to label the age analysis by the probe's relation to the
  test frame (same recording, same session, earlier session, pose change) instead of seconds:
  ladder rows carry no per-recording timestamp, so a probe from another recording of the same
  session had been given its in-recording offset (about 4 s) as its age. The rows are unchanged;
  `spike.py report` regenerates the corrected table.
- Post hoc, not deciding: `diag_stationarity.py` on the rotated session (16qam-full-g21) and a
  2.5 ft session (qpsk-full-g85), output quoted in the write-up.
- Superseded by run 3 after the landing review (Codex, `--base main`, one round, verdict FIX;
  receipt `~/.claude/codex-reviews/dweekly-cyrinx__research-c1-channel-shortening__0c784ab.md`).
  Findings that changed what was measured, all fixed in `62f9f16` with regression tests:
  - the A2 clock estimate used frames recorded after the tested frame, and received samples
    past the training symbols (payload), so the test frame's own payload could move it;
  - A1 trained against the transmitted prefix, which the transmitter's frame-wide clip makes
    depend on the payload; it now uses a reference prefix from a fixed payload;
  - within a session file, captures were ordered by their in-capture offset, so earlier
    captures were missed as probes; acquisition order is used now;
  - probe sources that fail the integrity check were not excluded;
  - goodput credited verified padding blocks of 128-byte records as payload;
  - `inputs.json` did not pin the screen runs' `trial.json` and record files, which decide
    which phone a capture is attributed to.
  Reporting findings fixed at the same time: the paired A0 count, the long-guard comparator's
  source and microphones, distinct frames against probe-frame pairs, band-mismatched probes
  listed apart, unknown `--only` names refused. Documentation findings (K = 1 against K = 8,
  own-training wording, the 4,096-tap exception) are corrected in the write-up.

## Run 3 (superseded, kept in `superseded/run-20261203T034302Z/`)

- Code at `62f9f16`, macOS (M4), niced, 12 minutes. Same recordings as runs 1 and 2 by
  SHA-256, plus the screen runs' metadata files now in `inputs.json`.
- Against run 2: pooled A2 1,150 to 1,071 of 2,328 (mostly the Pixel's 2026-11-22 frames: the
  clock estimate may now use only frames already received, and a frame with no earlier frame of
  its geometry has none); A1 510 to 511 of 3,456; A0 unchanged. Same-session earlier-capture
  probes now include the 12 first frames run 2 missed: 76 of 1,356. Every other age row is
  still 0. The verdict is unchanged.
- After the run, `report` lists age rows whose probe fit is below 3 dB apart as invalid (the
  first frames of the two 341 ms-guard sessions, whose prefix passes the integrity check but
  whose whole frame cannot be rebuilt). No row's data changed.

- Superseded by run 4 after a second Codex review on `a5a3fc6` (run because the merge gate needs a
  receipt at the head; verdict ESCALATE, receipt and escalation brief
  `~/.claude/codex-reviews/dweekly-cyrinx__research-c1-channel-shortening__a5a3fc6*`). Its
  recommended course was one corrected offline run, which run 4 is. Findings that changed what
  was measured, fixed in `44ca155` with regression tests:
  - the causal clock estimate refused to pair frames of one geometry from a scrambled and an
    unscrambled profile (their reference prefixes differ only in clip scale), so `-d` slot 1 on
    both phones had no clock estimate and recovered nothing;
  - the clock window ended at the end of the training symbols on the strongest path, so a path
    up to that much earlier brought payload into it; it now ends one training symbol earlier.
  Also fixed: per-decode rows give `age_s` as unknown (null) between recordings of one session;
  `report` labels legacy runs' goodput as padded block throughput; the development driver uses
  the decode-time clock. Documented, not changed: the filter is applied to the decoder's window,
  not the whole recording (the review measured one block of difference on two frames).

## Run 4 (superseded, kept in `superseded/run-20261203T042513Z/`)

- Code at `44ca155`, macOS (M4), niced, 6 minutes. Same inputs by SHA-256 as run 3.
- Against run 3: A2 1,071 to 1,149 of 2,328 (the Pixel's `-d` frames: 298 to 373 of 375; the
  Moto's 9 to 11), rotated 21 ms 266 to 267; A0 and A1 unchanged; every age row unchanged.
- Not reviewed again: the reviewer's cap and the one-round rule for this task.
- Superseded by run 5. The coordinator decided the second round's escalation for the run 4
  clock rule (under David's delegation of judgement on reviewer comments, 2026-12-01), and the
  review recorded with that decision (on `993feec`, verdict FIX, receipt
  `~/.claude/codex-reviews/dweekly-cyrinx__research-c1-channel-shortening__993feec.md`) found two
  things that changed what was measured, fixed in `7b37a7d` with tests (the two-path test fails
  without the fix):
  - A1's fit used received samples up to 800 samples before the end of the known prefix; on the
    Pixel the other microphone arrived 878 samples before the alignment, so payload entered the
    fit. A1 now drops the last 2,400 received samples (margin) for training and the integrity
    check.
  - The age analysis omitted the preregistered level-sweep sessions on the route as probe sources;
    six were added, and the two speaker-arrangement sessions are recorded as excluded with the
    reason.
  Also fixed: `report` refuses a run without `done.json`; bands missing in legacy rows are
  `unknown`; the generated E2 text says what K = 1 means; the write-up's Pixel goodput minimum
  and the rotated long-guard context counts. Other findings are in the follow-up issue.

## Run 5 (the result, `run-20261203T063017Z/`)

- Code at `7b37a7d`, macOS (M4), niced, 18 minutes. Same inputs by SHA-256 plus the added sessions.
- Against run 4: A2 unchanged (1,149 of 2,328); A1 511 to 534 of 3,456 (rotated 16 ms 5 to 77,
  21 ms 448 to 399); A0 unchanged; the age analysis gains 120 probe-frame pairs, all zero.
- Not reviewed again: the coordinator allowed one corrected run after the decided review.

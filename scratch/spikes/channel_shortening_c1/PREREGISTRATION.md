# Comparison 1 preregistration: receive-side channel shortening against long guards

Written 2026-12-02 before any scored run. The commit that adds this file is the freeze; the
scored run is made from a later commit whose harness files are listed in `results/RUNS.md`.
Nothing below may change after the scored run except by a new, numbered amendment that says
what it changes and why, with the earlier run kept.

## Question

On this desk's retained recordings, can a regularized channel-shortening filter applied to
the received audio before the FFT, trained only on what a receiver would legitimately have,
make short-guard frames decode, and what does it cost against simply using a long guard?

## Valid comparisons (coordinator correction, 2026-12-02)

A receiver-only change is compared on identical recorded audio: every arm that decodes a
short-guard frame decodes the same retained samples. A long-guard frame is a different
waveform and was transmitted at a different moment, so the long-guard arm is a different
recording of the same session and placement, never the same samples, and it is reported
beside the short-guard arms with that difference stated. Where a session holds no long-guard
frame at a comparable modulation, the long-guard arm is reported as not supported by the
recordings; no simulated outcome is substituted.

## Arms and what each is given

All arms decode with the C batch demodulator built from this checkout
(`cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity`, through
`scratch/garage/desk_receiver.py`), with the configuration the frame was sent with. Primary
receiver: the clock-corrected receiver on `main` (`CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1`);
the released receiver is reported beside it.

| Arm | Name | Given |
|---|---|---|
| A0 | **As decoded** | The short-guard frame's received audio, every microphone the recording holds (the decoder's automatic two-input selection with two). |
| A1 | **Own training** | The same audio, filtered by a filter trained only on the frame's own preamble (chirp and post-chirp guard) and two training symbols: `known_prefix` = 6144 + 2 (NFFT + CP) samples of the transmitted frame, and the received samples aligned to them. No payload sample enters. |
| A2 | **Earlier probe** | The same audio, filtered by a filter trained on one earlier frame on the same route (same device, direction and microphone set) used as a known probe: its whole transmitted waveform, its received audio, and the capture's clock offset measured from the spacing of the received known prefixes of two frames (`arms.capture_ppm`, received audio and nominal schedule only). A probe is a frame recorded strictly before the test frame. |
| A3 | **Long guard as recorded** | A long-guard frame (guard of 85 ms or more) of the same session and route, decoded as it is (A0's decoder) — different audio. |

Filter family (`teq.py`), fixed for A1 and A2: ridge least-squares response over delays
[-precursor, tail); target = the `target_len`-sample window of the strongest microphone's
response holding most energy; per-microphone filters W_m = B C conj(H_m)/s_m / (sum |H_m|^2/s_m
+ lam mean_band), summed into one channel; cut to `filt_len` taps where they hold most energy.

Primary parameters, chosen on the development split only (`dev_explore.py`, see RUNS.md):

| Parameter | A1 own training | A2 earlier probe |
|---|---:|---:|
| precursor (samples) | 800 | 1000 |
| tail (samples) | 8000 | 12000 |
| ridge (relative) | 1e-3 | 3e-4 |
| target_len (samples) | 200 | 200 |
| lam (relative) | 1e-2 | 1e-2 |
| filt_len (taps) | 65536 | 65536 |

## Recordings and the split

One room, one desk, one Mac. There is no true held-out room or Mac. The split is by session
(day, time, placement, pose) and, where possible, device.

**Development (looked at while choosing the filter family and parameters):**

- `scrambler-air-20261130-a` (Moto G 20 cm, Pixel 7a 63 cm; profiles 7 and 2, 5 ms guard).
  Already analysed by the Codex investigation of 2026-11-30, so it could not be held out.
- `ladder-desk-2p5ft-down-20261110T174246`, `ladder-desk-2p5ft-up-20261110T174746` (Pixel
  7a at 2.5 ft, 2026-11-10 17:42 and 17:47; 16 ms and longer guards, microphone 0 only).

**Scoring (scored once, by `spike.py run`):**

- **S1 Same placement, minutes later, both directions.** `ladder-desk-2p5ft-chirpguard341ms-down-20261110T175044`
  and `-up-20261110T175242`. Short guard: `base-qpsk-full-g16` (2048 / 768). Medium:
  `qpsk-full-g43` (4096 / 2048). Long-guard arm: `qpsk-full-g85` and `qpsk-full-g171`, same
  capture session, same modulation and code rate (QPSK r1/2).
- **S2 Pose change.** `ladder-desk-evening-pass6-down-20261110T222230` (evening) and
  `ladder-desk-rotated-repeat6-down-20261111T102846` (next morning, rotated), Pixel downlink,
  both microphones. Short guard: `16qam-full-g16-n4k` (4096 / 768) and `16qam-full-g21`
  (8192 / 1024). Long-guard arm for the evening: `16qam-full-g171-n16k` of
  `ladder-desk-evening-repeat4-down-20261110T215057` (same evening, 16-QAM r1/2, 25 min
  earlier). The rotated session recorded long guards only at 64-QAM r3/4 and 256-QAM; those
  are reported for context and are not a like-for-like long-guard arm.
- **S3 Other day, other placement, both phones, registered profiles.**
  `scrambler-air-20261122-a` (profiles 7 and 2, 5 ms guard), `-c` and `-d` (profiles 6 and
  1, 16 ms guard), Moto G and Pixel 7a. Run `-b` is excluded as recorded invalid
  (NEGATIVE_FINDINGS entry 28). Unscrambled zero-padded records are excluded from the test
  set because they fail in digital loopback with no room (entry 26). No long-guard frame was
  recorded in these captures; the long-guard arm is the recorded result of
  `sparse-air-20261122-a` (same day, about 9.5 h earlier, placement not recorded as the same),
  quoted, not re-decoded, and labelled as such.

What the split can show: whether a filter whose form and parameters were fixed on the
2026-11-30 captures and the first 2026-11-10 session works on other sessions, another day,
another placement and a changed pose of the same room and Mac, on two phone models. What it
cannot show: anything about another room, another Mac, motion during a frame, or a phone not
in this list. Every scored session is the same desk.

## Probes for A2 and the age of training

A2 primary: the probe is the nearest earlier frame in the same capture (S1: frame 0 of the
same cell for frame 1, about 4.5 s; S2: frame 0 of the same cell and run; S3: the nearest
earlier dense frame of the same capture). A test frame with no earlier frame in its capture
(the first frame) has no A2 primary result and is counted as not tested.

Age decay (mic 0 only, so probes from mono and stereo sessions are comparable): every
short-guard test frame in S1 and S2 is also decoded with filters trained on, as available:
the nearest earlier frame in the capture; the first frame of the same session; the first
frame of every earlier session on the same route (development sessions are allowed as
probe sources: they are training data). Results are tabulated by age bin: under 10 s, 10 s
to 2 min, 2 to 30 min, 30 min to 6 h at the same placement, and across the pose change
(evening to rotated, about 12 h).

## Metrics

- Verified blocks: CRC-valid and byte-equal to the transmitted block at its position
  (ordered), per frame, primary receiver; released receiver beside it.
- Goodput: verified payload bits / airtime of the frame (frame samples / 48 kHz). A2 also
  counts the probe: (verified bits) / (frame airtime + probe airtime / K) for K = 8 (primary)
  and K = 1. A1 needs no extra airtime: its training is part of every frame.
- Filter figures: shortening ratio (energy of the combined response inside the target window
  over outside, dB), noise-enhancement factor (dB), fit SNR of the training, filter length.
- Decoder error-vector magnitude.
- Sensitivity (A2, S1 and S2, reported, never used to choose): one factor at a time from the
  primary: lam in {1e-3, 1e-1}; target_len in {1, CP - 40}; filt_len in {1024, 4096, 16384};
  tail in {4800}; ridge in {3e-3}.

## Endpoints and decision rules (descriptive; nothing here is promoted)

- E1 (primary): pooled verified-block fraction of the scored short-guard frames, A0, A1, A2,
  primary receiver.
- E2: for each S1 cell and the S2 evening session, A2 goodput (K = 8) against A3 goodput, by
  frame median and minimum.
- The answer is "yes, a shortening filter makes short-guard frames decode here" only if A2
  recovers at least 90% of scored short-guard blocks pooled and at least 50% in every scored
  session. It is "the filter delivers more than a long guard" only where A2's minimum frame
  goodput (K = 8) is at least 1.05 times A3's median in the same session. Anything else is
  reported as a negative or mixed result in the same detail.
- A1 is reported in full whatever it shows.

## Integrity checks (made before scoring each session; a failure excludes the session and is reported)

- The rebuilt transmission of a screen run matches its recorded SHA-256.
- For a ladder session, the training fit SNR of A1 on every frame is at least 3 dB (a
  waveform not matching the recording fits at about 0 dB).
- No arm reads `Frame.expected` (enforced by test).

## Stop condition

The scored run happens once. If a harness defect that changes what is measured is found
after it, the run is repeated from the corrected commit as a new run and the old one kept as
superseded, as C3-11 did.

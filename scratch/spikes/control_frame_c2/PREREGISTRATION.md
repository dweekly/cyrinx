# Comparison 2 preregistration: a compact control frame

Written 2026-12-02 before any scored run. The commit that adds this file is the freeze. The
candidates are frozen as the code at that commit (`compact_ofdm.py`, `hopped_mfsk.py`,
`clib_core.py`, `bearer.py`); the scored run is made from a later commit whose harness files
are hashed into the run's `manifest.json`. Nothing below changes after the scored run except by
a numbered amendment, with the earlier run kept.

## Question

Is there a control frame of well under one second of airtime that carries the session engine's
real control messages in both directions on this desk's measured channels, with blind
acquisition?

## Valid comparisons (coordinator correction, 2026-12-02)

Different waveforms cannot be compared on one recording: a recording of one waveform says
nothing about another that was never played there. So the candidates are compared by
synthesizing each through the same measured impulse responses, room tone and clock offsets,
trial by trial (trial i of a cell gives every candidate the same lead-in, clock offset,
room-tone offset and message). Every number from that comparison is **simulated**. A recording
is used only for a candidate whose own waveform it contains (below), and is reported apart.

The Gemini review's account of why the MFSK uplink failed (short symbols smeared by the tail)
is not taken as established: the tested geometry is 120 ms symbols with a 45 ms skip, eight
simultaneous 16-tone blocks. Whether hopping helps is a question this comparison answers.

## Candidates, as built

| Name | What | Airtime, 16-byte slot / 64-byte slot |
|---|---|---|
| **Compact OFDM** (a) | `compact_ofdm.py`: 2 to 10 kHz chirp (85 ms), 43 ms gap, two known training symbols, then one data symbol (16-byte slot) or two (64-byte slot); 4,096-point FFT with a 4,096-sample (85 ms) cyclic prefix; 683 bins, every eighth a pilot; type, length and CRC-32; scrambled; K=7 rate-1/2 convolutional code repeated cyclically to fill the carriers (at least twice), interleaved across all carriers; QPSK; clipped at 3 sigma. Blind receiver: normalized chirp correlation, threshold 0.12, strongest peak in the refinement window, 512-sample backoff; channel from the two training symbols; per-symbol pilot timing and phase; soft Viterbi; the CRC, type and length decide the slot. | 0.64 s / 0.81 s |
| **C MFSK, 240 ms** (b) | The C control bearer on `main` (`cyrinx_control_encode`, `cyrinx_control_rx_*`), geometry `S240_K165`, built from this checkout, called through ctypes; default threshold 0.12, mono, every class. | 2.09 s / 6.17 s |
| **C MFSK, 360 ms** (b) | The same at `S360_K285`. | 3.05 s / 9.17 s |
| **Hopped MFSK** (c) | `hopped_mfsk.py`: the C bearer's body, RS(15,11) code, interleaving and chirp; 256 tones 50 Hz apart from 2 kHz in four banks, symbol s on bank s mod 4 only, four nibbles per symbol, 60 ms symbols with the last 40 ms integrated; soft decisions as generalized minimum-distance decoding (errors only, then the 2 and then 4 least confident positions erased), the frame CRC decides. | 1.07 s / 3.11 s |
| **Frame bearer** (d), baseline | The live link's default control path: the message in the `C7` envelope at the start of one whole frame of profile 12 (Mac to phone, 3.97 s) or profile 14 (phone to Mac, 4.22 s), decoded by the C batch decoder with the profile's clock-corrected receiver; delivered when block 0 is valid and the envelope and its CRC hold the message. | 3.97 s / 4.22 s |

All candidates are sent at the same digital peak (0.5), the benchmark contract's primary drive
class for a peak-limited comparison. One microphone (0) at the receiver for every candidate.
The 64-byte frames carry the engine's largest acknowledgement; the 16-byte frames carry
beacons, grants and receipts (the engine's 13-byte receipt uses the same 16-byte slot in every
candidate, and a whole frame in the baseline).

## Channels and the split

- **Development** (looked at while building the candidates and harness): the nine C3-11 links
  (crosscal sweeps of 2026-11-10 and -11, Pixel 7a at 2.5 ft, Mac to phone and phone to Mac,
  microphone 0) and synthetic channels in the tests. The C3-11 comparison and its post hoc
  exploration already used these links.
- **Scoring** (scored once): the 2026-11-30 placements, Moto G at about 20 cm and Pixel 7a at
  about 63 cm, both directions: a different day, a different placement, and a second phone
  model (Moto G) never used in any earlier simulated comparison. No sweep was recorded there, so
  each response is estimated by ridge least squares from one retained 171 ms-guard ladder frame
  with its clock offset removed, cut where the estimate meets its own noise floor
  (`channels.denoise`), with room tone from the same capture after the frames
  (`channels.SCORE_SOURCES`). Before freezing, only the estimates' fit SNR, gain and decay
  were inspected, to choose the noise-floor cut; no candidate was run on them.

What the split can show: whether a candidate built and checked on one placement and phone
holds at two other placements and a second phone model in the same room, in simulation.
What it cannot show: another room, motion, another Mac, speaker or microphone nonlinearity
not captured by a linear response, the operating system's processing on a live session, or
anything over the air. The scoring responses are least-squares estimates, not sweeps.

Cells: each scoring link at 0 dB and 10 dB of extra attenuation; message sizes 16 and 64
bytes; 300 trials per (link, attenuation, size), every candidate on every trial. Clock offsets
drawn from {-60, -30, -8, 0, 8, 30, 60} ppm, lead-in 0.25 to 0.75 s, master seed 2026120202.

## Endpoints

- **Primary: transactions completed within 10 s.** Two transactions, each in both initiator
  directions, on each scoring session (the Moto pair of links and the Pixel pair):
  beacon-and-reply (16 bytes each way) and grant-and-receipt (16 bytes out, the 64-byte
  acknowledgement back). Each is built as an **observed sequence**: consecutive fresh trials
  of the request direction and of the reply direction, retried until both arrive in the same
  round, each round costing request airtime + reply airtime + 2 x 0.65 s (the live link's
  0.1 s lead-in, 0.05 s tail and 0.5 s turn guard per transmission); a sequence is failed once
  its next round would end after 20 s. Up to 150 sequences per cell, no trial reused.
- **Why 10 s and 150 sequences.** The endpoint is the observed fraction of sequences that
  finished, so no per-attempt bound is fed into a retry formula (the C3-11 scorer did that).
  Ten seconds is the engine's default beacon interval: a discovery exchange that cannot finish
  inside one interval collides with the next. At 5 s the arithmetic alone excludes every
  candidate whose single round exceeds 5 s (both C MFSK geometries and the frame bearer)
  whatever its reliability, so 5 s is reported but cannot rank them. 150 sequences give a
  Wilson 95% lower bound of 0.975 at 150/150 and require at least 143/150 for a lower bound of
  0.90.
- **Pass, per candidate:** Wilson 95% lower bound of at least 0.90 within 10 s in every
  scoring session x transaction x initiator cell at 0 dB; zero wrong payloads; zero false
  deliveries on negative audio. Reported also at 10 dB, which does not decide.
- **Answer.** "Yes, a compact control frame works on these measured channels" only if a
  candidate whose frames are under 1 s for both slots (compact OFDM; hopped MFSK's 64-byte
  frame is 3.11 s, so it can satisfy at most the 16-byte half) passes. Otherwise the answer is
  no, with the cells that failed.
- **Secondary:** per-message delivery by link, size and attenuation; the 5 s and 20 s
  fractions; median and 90th percentile completion time.
- **False acquisition:** each candidate's receiver run over the C3-11 negative corpora,
  unchanged (1 h white noise, 1 h pink noise, 1 h of retained room tone tiled from about two
  minutes of unique audio, 107 min of retained over-the-air bulk OFDM recordings); detections
  and deliveries counted. The frame bearer is run in windows of one frame plus 1 s, every half
  frame, for each of its two profiles.

## Recordings that contain a candidate's own waveform

Only the baseline (d) has been played over the air: profile 12 frames carrying short
128-byte records at the start of block 0, `desk-air-20261201-12` (Mac to Moto G and Pixel 7a,
the same placements as the scoring links, about 3 hours later), replayed through the batch
decoder (`scrambler_air_screen.py replay`). That is recording evidence for the downlink half
of the baseline only. No compact OFDM, hopped MFSK or C MFSK frame at 240 or 360 ms has been
played at these placements; their results are simulated only, and the write-up lists the
paired over-the-air trial that would test them. If the cold-start agent's archives contain any
candidate's frames by the time of the scored run, they are listed but not scored here.

## Stop condition

One scored run. A harness defect that changes what is measured, found afterwards, means a new
run from the corrected commit with the old one kept as superseded.

## Amendment 1 (2026-12-03, before the addendum run): the device-pair matrix

A fresh scoring set recorded after this design was frozen: the cold-start agent's matrix round
`matrix-20261202/m1-20261202-210531` (2026-12-02, 21:05 to 21:21 PST), exponential sweeps for all
six ordered pairs of Mac, Pixel 7a and Moto G, including phone to phone. `addendum_matrix.py`
passes the compact OFDM candidate, unchanged and not retuned, through each pair's `both`-output
sweep response on microphone 0 (deconvolved with the sweep's inverse, scaled to absolute gain,
cut at its noise floor) with that receiver's idle-minute room tone, using the same trial
construction, 300 trials per link, attenuation (0, 10 dB) and size (16, 64 bytes), and the same
transaction endpoint and bar (Wilson 95% lower bound at least 0.90 within 10 s, at 0 dB) for the
three device pairs in both initiator directions. Only the compact frame is run; no other
candidate and no false-acquisition corpus (its receiver is unchanged). Simulated, like the rest.

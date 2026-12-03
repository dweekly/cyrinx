# Comparison 2: a compact control frame — 2026-12-02

## In plain English

Before two devices exchange data, they trade short control messages: a 16-byte "here I am",
a 16-byte grant of the turn to talk, and acknowledgements of 13 to 64 bytes. Today the live
link sends each of them as a whole four-second data frame, because that is what has crossed
the desk. This comparison asked whether a much shorter control frame would carry those
messages in both directions on the desk's measured channels, found without being told when it
starts.

In simulation through responses measured at the 2026-11-30 placements (Moto G at about 20 cm,
Pixel 7a at about 63 cm), **yes, for the two message sizes tested**: a compact coded OFDM frame
of 0.64 s (16-byte slot) or 0.81 s (64-byte slot) delivered all 4,800 of its trial messages
(2,400 at each of two volume levels), finished every beacon-and-reply and every
grant-and-receipt exchange in one round (2.6 to 2.8 s including the live link's turn overhead),
and produced no false message in 4.8 hours of noise, room tone and recorded data frames. The C control bearer at its 240 and 360 ms symbol lengths, a frequency-hopped variant
of it, and the four-second frame bearer each failed at least one phone, direction or
transaction within the preregistered 10 s.

This is **simulated** evidence: every message was a computed waveform passed through
measured room responses with recorded background noise and a clock mismatch. Nothing new was
played through a speaker. The compact frame has never been transmitted over the air. The result
is run 3, made after two review rounds found defects in how the frame bearer's scan of
non-signal audio was measured (trial outcomes never changed); run 3 was reviewed once more after
that correction, before merging, and findings that did not change the measurement are in the
follow-up issue linked from the pull request (#241).

## What was asked

Is there a control frame of well under one second that carries the engine's real control
messages in both directions on this desk's measured channels, with blind acquisition?
Candidates: (a) a compact OFDM frame; (b) the C MFSK receiver on `main` at its 240 and 360 ms
geometries; (c) a frequency-hopped MFSK variant with soft decisions; (d) the current frame
bearer as baseline. Score complete delivery of the real message sizes by direction, false
acquisitions on negative audio, and the time to complete a beacon-and-reply and a
grant-and-receipt transaction including retries as observed sequences.

## Method

Preregistered in
[PREREGISTRATION.md](../../scratch/spikes/control_frame_c2/PREREGISTRATION.md) (commit
`991ecb4`, before the scored run); run log in
[results/RUNS.md](../../scratch/spikes/control_frame_c2/results/RUNS.md). Two corrections from
the coordinator are in the preregistration: different waveforms are compared by synthesis
through the same measured responses, never on a recording of only one of them; and the
Gemini review's account of the MFSK uplink failure was not assumed.

| Candidate | What | Airtime 16 B / 64 B |
|---|---|---|
| Compact OFDM (a) | 2 to 10 kHz chirp, two training symbols, 1 or 2 data symbols; 4,096-point FFT, 85 ms cyclic prefix; K=7 rate-1/2 code repeated to fill the carriers, interleaved across frequency; QPSK; CRC-protected type and length; blind receiver with per-symbol pilot tracking (`compact_ofdm.py`) | 0.64 s / 0.81 s |
| C MFSK 240 ms (b) | The C control encoder and streaming receiver on `main`, `S240_K165`, built from this checkout and called directly | 2.09 s / 6.17 s |
| C MFSK 360 ms (b) | The same at `S360_K285` | 3.05 s / 9.17 s |
| Hopped MFSK (c) | The C bearer's body and RS code; four disjoint tone banks used in turn, 60 ms symbols, generalized minimum-distance soft decoding (`hopped_mfsk.py`) | 1.07 s / 3.11 s |
| Frame bearer (d) | The live link's control envelope in one profile 12 frame (Mac to phone) or profile 14 frame (phone to Mac), C batch decoder | 3.97 s / 4.22 s |

Each trial passed one message of every candidate through the same measured link with the same
lead-in, clock offset (0, ±8, ±30 or ±60 ppm) and room-tone segment, at the same digital peak,
one microphone at the receiver. Development used the nine C3-11 links (2026-11-10 and -11,
Pixel at 2.5 ft). Scoring used four links estimated from retained 2026-11-30 ladder frames
(Moto G and Pixel 7a, both directions), a placement and a phone model no earlier simulated
comparison used: 300 trials per link, attenuation (0 and 10 dB extra) and message size, every
candidate on every trial; 24,000 transmissions in all, of which 20,916 were delivered.

Transactions were built from those trials as observed sequences: a round is a request and a
reply, each costing its airtime plus 0.65 s (the live link's lead-in, tail and turn guard); a
lost request costs the same as a lost reply; a sequence is failed past 20 s. 150 sequences per
cell. The endpoint is the observed fraction finished within 10 s with its Wilson 95% interval;
10 s is a latency target taken from the engine's nominal beacon interval, not a deadline at
which a late exchange would collide (the engine schedules its next beacon after the interval
plus jitter, and defers it while the channel is busy); a pass needs a lower bound of 0.90 (143 of 150) in every
cell at 0 dB. At 5 s the arithmetic alone rules out every candidate whose one round exceeds 5 s,
so 5 s is reported but cannot rank those.

## Results (scored run 3, `score-20261203T051533Z`, simulated)

Runs 1 and 2 are kept under `results/superseded/`. Both reviews of this comparison found the
frame bearer's negative-audio scan could step over a frame (run 1 used a coarser stride than
preregistered; run 2's windows, at the preregistered stride, still left blind intervals); run 3
uses windows of a frame plus one stride plus 1 s, so every start position is covered, and
refuses an incomplete negative corpus. All 24,000 trial outcomes are identical in the three
runs, and the frame bearer delivered nothing from negative audio in any of them. The second
review's verdict was ESCALATE (cover every start or narrow the claim); its recommended course,
the amended scan and a repeated run, is run 3, which has not itself been reviewed.

### Messages delivered (of 300), 0 dB / 10 dB extra attenuation

| Candidate | Size | Moto, Mac to phone | Moto, phone to Mac | Pixel, Mac to phone | Pixel, phone to Mac |
|---|---:|---|---|---|---|
| Compact OFDM | 16 | 300 / 300 | 300 / 300 | 300 / 300 | 300 / 300 |
| Compact OFDM | 64 | 300 / 300 | 300 / 300 | 300 / 300 | 300 / 300 |
| C MFSK 240 ms | 16 | 300 / 300 | 239 / 251 | 300 / 300 | 285 / 284 |
| C MFSK 240 ms | 64 | 300 / 300 | 171 / 178 | 300 / 300 | 273 / 275 |
| C MFSK 360 ms | 16 | 300 / 300 | 251 / 259 | 300 / 300 | 287 / 286 |
| C MFSK 360 ms | 64 | 300 / 300 | 191 / 184 | 300 / 299 | 269 / 273 |
| Hopped MFSK | 16 | 300 / 300 | 291 / 293 | 299 / 296 | 102 / 116 |
| Hopped MFSK | 64 | 300 / 300 | 275 / 286 | 295 / 295 | 8 / 5 |
| Frame bearer | 16 | 300 / 300 | 300 / 300 | 0 / 0 | 300 / 300 |
| Frame bearer | 64 | 300 / 300 | 300 / 300 | 0 / 0 | 300 / 300 |

No candidate delivered a wrong payload.

### Transactions finished within 10 s, 0 dB (of 150 sequences unless stated)

| Candidate | Round | Beacon-reply, Moto | Beacon-reply, Pixel | Grant-receipt, Moto (Mac / phone initiates) | Grant-receipt, Pixel (Mac / phone) | Passes |
|---|---:|---|---|---|---|---|
| Compact OFDM | 2.58 / 2.75 s | 150 | 150 | 150 / 150 | 150 / 150 | yes (lower bound 0.975) |
| C MFSK 240 ms | 5.48 / 9.56 s | 121 | 139 | 91 / 120 | 139 / 139 | no |
| C MFSK 360 ms | 7.40 / 13.52 s | 127 | 141 | 0 / 0 (one round is 13.5 s) | 0 / 0 | no |
| Hopped MFSK | 3.44 / 5.48 s | 150 | 60 of 116 (Mac) / 61 of 116 (phone) | 139 / 144 | 3 of 103 / 42 of 138 | no |
| Frame bearer | 9.49 s | 150 | 0 | 150 / 150 | 0 / 0 | no |

For beacon-and-reply, Mac-initiated and phone-initiated sequences coincide where the
Mac-to-phone leg never failed (every candidate on the Moto; all but hopped MFSK on the Pixel).
Fewer than 150 sequences means the trial pool ran out. At 10 dB every candidate's overall
decision was the same, though individual cells moved (the 240 ms C bearer's Pixel beacon
exchange went from 139 to 147 of 150). The compact frame finished
every transaction in one round, so its 5 s figure is also 150 of 150; no other candidate
finished any grant-and-receipt within 5 s.

### False acquisition (C3-11 negative corpora, unchanged)

No candidate delivered any message from 1 h of white noise, 1 h of pink noise, 1 h of retained
room tone (about two minutes of unique audio, tiled) or 107 minutes of retained over-the-air
bulk OFDM recordings. The compact OFDM receiver crossed its detection threshold 326 times in
the bulk OFDM recordings (their 2 to 16 kHz chirps resemble its 2 to 10 kHz one) and decoded
none of them; the MFSK receivers crossed it 6 times each; none crossed it on noise or room tone.
Each detection that decodes as nothing costs the compact receiver one decode attempt per slot.

### On the recordings themselves

Only the baseline's waveform has been played at these placements: replaying
`desk-air-20261201-12` (profile 12, Mac to both phones, about three hours after the ladder
frames the scoring links came from) through the batch decoder recovered block 0, where a
control envelope would sit, in all 8 frames, the Pixel with both of its microphones. The
simulation's 0 of 300 for the frame bearer on the Pixel's downlink is a single-microphone
result and agrees with the retained ladder recording at that placement, where microphone 0
alone recovered none of profile 12's geometry
([DESK_PROFILES.md](../DESK_PROFILES.md), retained-recordings table). The live link's frame
bearer may therefore do better on the Pixel than this table shows, at the same four-second
cost. No compact OFDM, hopped MFSK or C MFSK frame at 240 or 360 ms was in any retained
recording. The cold-start agent's 2026-12-02 recordings (`coldstart-20261202`, present at the
time of the run) hold live-link attempts with the default settings, whose control path is the
frame bearer; as preregistered they are listed, not scored here.

### Post hoc margin (not part of the decision)

`explore_post_hoc.py`, 16-byte messages, 60 trials per cell, extra attenuation beyond the
scored 10 dB:

| Candidate | Moto down +20/+30/+40 dB | Moto up | Pixel down | Pixel up |
|---|---|---|---|---|
| Compact OFDM | 60 / 60 / 59 | 60 / 60 / 60 | 60 / 60 / 0 | 60 / 59 / 0 |
| C MFSK 360 ms | 60 / 60 / 60 | 51 / 49 / 42 | 60 / 60 / 0 | 55 / 0 / 0 |
| Hopped MFSK | 60 / 60 / 60 | 57 / 58 / 54 | 60 / 60 / 0 | 18 / 0 / 0 |
| Frame bearer | 60 / 31 / 0 | 60 / 60 / 37 | 0 / 0 / 0 | 55 / 9 / 0 |

Output: `results/superseded/score-20261203T032931Z/post_hoc_attenuation.md` (made beside run 1; the
trial code it uses did not change in run 2).

## Addendum: the device-pair matrix (2026-12-03, simulated)

The cold-start agent's matrix round `m1-20261202-210531` swept every ordered pair of the Mac,
Pixel 7a and Moto G at the volumes as found, including phone to phone. Those responses were
recorded after this comparison's design was frozen, so they are a fresh scoring set; the compact
frame was run through them unchanged and not retuned (preregistration amendment 1,
`addendum_matrix.py`, `results/matrix-addendum-20261203/`). Each link is the `both`-output sweep on
microphone 0, at absolute gain, with that receiver's idle-minute room tone; 300 trials per link,
attenuation and size, as in the main run. This addendum has not been reviewed.

| Link | Gain dB | Room tone dBFS | 16 B, 0 / 10 dB | 64 B, 0 / 10 dB |
|---|---:|---:|---|---|
| Mac to Pixel | -37.7 | -81.5 | 300 / 300 | 300 / 300 |
| Mac to Moto | -20.2 | -69.0 | 300 / 300 | 300 / 300 |
| Pixel to Mac | -23.3 | -43.7 | 300 / 300 | 300 / 298 |
| Pixel to Moto | -26.4 | -73.4 | 300 / 300 | 300 / 300 |
| Moto to Mac | -8.7 | -39.3 | 300 / 300 | 300 / 300 |
| Moto to Pixel | -33.5 | -83.4 | 300 / 300 | 300 / 300 |

No wrong payload. Every beacon-and-reply and grant-and-receipt exchange, for each of the three
device pairs in both initiator directions, finished within 10 s in 150 of 150 sequences at 0 and
10 dB (Wilson lower bound 0.975); all but 2 of 3,600 also within 5 s.

This is the same linear model as the main run, and the matrix's own over-the-air recordings show
what such a model can miss: in the same round the desk profiles 11 to 13, with 85 to 171 ms
guards, recovered none of their blocks from the Pixel to the Mac; and at the lower volume the Mac
and Pixel passed 1 of 5 cold starts, the Mac's recording of attempt D1 holding four of the Pixel's
frames found by their chirps with no block recovered (failure at demodulation, not acquisition;
`docs/research/cold-start-matrix-2026-12-02.md` on branch `research/cold-start-matrix`). Whether
the compact frame would fare differently there is exactly what the over-the-air trial below has to
show; the simulation cannot.

## What this does and does not show

- On linear models of two placements of this desk, with retained room tone and realistic
  clock offsets, a 0.64 to 0.81 s coded OFDM frame carried random 16-byte and 64-byte messages
  (the two slot sizes; a 13-byte receipt uses the 16-byte slot but was not itself sent through
  the measured links) in both directions, blind, with no false delivery in the negative corpora, and was the only
  candidate that met the preregistered transaction bar.
- It does not show over-the-air behavior. A linear response with additive room tone leaves out
  speaker and microphone nonlinearity, automatic gain or noise processing in the phones, motion,
  and changes between recordings (comparison 1 found the response itself changed between
  recordings of one session). The scoring responses are least-squares estimates from one frame
  each, cut at their noise floor, not swept measurements.
- It does not show anything about another room, another Mac, another phone, or two phones
  talking to each other.
- It contradicts the Gemini review's expectation that a frequency-hopped MFSK is the better
  bootstrap: the hopped design delivered more on the Moto's uplink (291 against 239 of 300 for
  the 240 ms C bearer at 16 bytes) and far less on the Pixel's uplink (102 against 285). The
  two designs differ in symbol length, tone layout and decoding as well as hopping, so neither
  result isolates hopping or the room's tail as the cause (the simulated Moto uplink response
  ends before the 240 ms bearer's 165 ms skip does). It agrees with the Codex review's
  proposal to fund the compact OFDM frame first. The coordinator's correction stands: the
  hopped variant answered the question, it did not confirm the premise.
- The C MFSK bearer's failures here are mostly in the phone-to-Mac direction and in the time its
  long frames take, as in C3-11; at 360 ms one grant-and-receipt round alone is 13.5 s.

## What an over-the-air trial of the compact frame needs

- **Waveform files.** `compact_ofdm.encode` for: 16-byte beacon, 16-byte grant, 13-byte
  receipt, 64-byte acknowledgement, each with a recorded payload, at the same digital peak as a
  frame-bearer control (profile 12 downlink, profile 14 uplink) sent in the same session as the
  paired control. A paired trial interleaves compact frames and frame-bearer frames carrying
  the same messages, in balanced order, at the placement's current volume.
- **Directions and devices.** Both directions, Mac to Moto G and Mac to Pixel 7a and back, at
  the 2026-11-30 placements (20 cm and 63 cm) first, then one placement farther away; the
  phone records both microphones but the compact receiver is scored on microphone 0, as here.
- **What it must show.** Blind delivery from a continuous recording (the receiver is run over
  the whole capture), every message size, both directions, at least the transaction bar used
  here on observed sequences, and the false-detection count on the same session's idle audio.
- **What an integration would then have to prove.** A C implementation reproducing the Python
  receiver's decisions sample for sample, chunk-independent streaming like the C control
  receiver, the session engine's control classes mapped onto it, and the same results in a
  second room.

## Reproduction

```sh
ln -s /path/to/main/checkout/.venv .venv          # in a worktree
./scripts/test-research.sh                          # includes this spike's tests (synthetic only)
cd scratch/spikes/control_frame_c2
../../../.venv/bin/python spike.py run --split score --trials 300 --workers 10
                                                    # ~13 to 17 min on an M4, needs ~/dev/cyrinx-artifacts/garage
../../../.venv/bin/python spike.py report results/score-20261203T051533Z
../../../.venv/bin/python explore_post_hoc.py /tmp/post_hoc.jsonl --trials 60
```

Inputs are recorded by SHA-256 in the run's `manifest.json`; every trial's randomness comes
from its own seed (master seed 2026120202), so worker count and order do not change a row.

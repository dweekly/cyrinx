# Desk profiles and the clock-corrected receiver

Status: built in the C core, Swift, the Kotlin probe and the replay; measured in digital
loopback, by replaying retained recordings, and over the air on one desk. Profiles 11, 12 and 13
passed the over-the-air screen below on 2026-12-01. Profiles 12 and 14 carried the messages of the
[cold-start study](research/cold-start-matrix-2026-12-02.md) on 2026-12-02, from `main`. The
same study sent single frames of all five in every direction (its device-pair table). Profile 16 was
added on 2026-12-24 and carried frames between two phones that day. Written 2026-11-30, status
updated 2026-12-24.

## In plain English

On 2026-11-30 the dense frames of registered profiles 2 and 7, the two sent that evening, did
not decode between a MacBook and a phone across a desk (a Moto G at 20 cm, a Pixel 7a at
63 cm). An independent analysis traced this to the room's echo arriving after their short guard
interval. Settings with a much longer guard did decode. For the three Mac-to-phone settings that
became profiles 11 to 13, the shipped receiver recovered every block on the Moto G and none on
the Pixel 7a; a research receiver recovered every block on the Pixel with both of its
microphones. That receiver measures how far apart the two devices' audio clocks run (tens of
parts per million) and corrects for it, and it fits the timing of each symbol using all of its
pilot tones at once. In the phone-to-Mac direction the shipped receiver recovered 22 of 22 and 45 of 46 blocks from
the Moto G at the profile-14 and profile-15 settings, and 10 of 22 and 0 of 46 from the Pixel 7a,
where the research receiver recovered 22 of 22 and 44 of 46
([desk-distance research](research/desk-distance-2026-11-30.md)).

This change moves that receiver into the library and registers five such geometries as
profiles 11 to 15. Each profile says which receiver decodes it, so a caller does nothing
different: look the profile up, encode, decode. The older profiles keep the receiver they had,
and their results are unchanged bit for bit. The new profiles are experimental. They have been
measured in a simulated channel and by replaying that evening's recordings, which were sent
unscrambled. On 2026-12-01 a smoke test on an integration branch carried profile 12 to both
phones and profile 14 from both phones, three frames each way, every one whole; that branch
held other work that had not merged. Later that night the over-the-air
screen below passed for profiles 11, 12 and 13, Mac to both phones; profiles 14 and 15 are
phone-to-Mac geometries, which the screen does not send.

On 2026-12-24 profile 16 joined them: the band of profile 14, but four times as many bytes in a frame
of about the same length. A 10.8 KB message, 44 blocks, fits in one frame of 4.5 seconds instead of
four of 4.2. That is the sound alone, and a link takes messages over 4,096 bytes only when both ends
raise their limit. It needs a better path: with one of two microphones it lost blocks where profile 14
lost none. Nothing uses it unless a caller asks for it by
its number.

Profiles 17 and 18 are the same kind of sound made short, for small messages and for sending a few
lost pieces again. In simulated rooms a frame of profile 17 arrived whole about as often as one of
profile 14, and more often with a phone held in the hand, but it carries 3 blocks and not 11 (table
below): 744 bytes in 1.4 seconds. Profile 18 is profile 16 with 4 symbols instead of 15: 12 blocks (2,976 bytes) in 1.7
seconds. The live link sends the last few blocks of a message in profile 17 to a device that listens
for profile 14 ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "The short data frame"); nothing uses 18 yet.

## The profiles

All eight are scrambled (`CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1`), rate 1/2 except profiles 16 and 18 (2/3), 48 kHz, 8192-point
FFT, a pilot every 8 bins, amplitude 0.5, clip 3.3 sigma, chirp 2000 to 16000 Hz, classification
experimental, and name `CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1`. Profiles 11 to 15 each take the geometry,
amplitude, clip and chirp of one cell of `scratch/garage/ladder.py` as sent on 2026-11-30
(`clib.make_cfg` defaults with `--amp 0.5`).

| ID | Name | Modulation | Band (Hz) | Guard (samples, ms) | Symbols | Frame (samples, s) | Payload bytes | Blocks | Ladder cell |
|---:|---|---|---|---|---:|---|---:|---:|---|
| 11 | Desk QPSK | QPSK | 300 to 23000 | 4096, 85.3 | 13 | 190464, 3.968 | 5376 | 21 | `qpsk-full-g85` (downlink) |
| 12 | Desk 16-QAM | 16-QAM | 300 to 23000 | 4096, 85.3 | 13 | 190464, 3.968 | 10752 | 42 | `16qam-full-g85` (downlink) |
| 13 | Desk 16-QAM, long guard | 16-QAM | 300 to 23000 | 8192, 170.7 | 10 | 202752, 4.224 | 8192 | 32 | `16qam-full-g171` (downlink) |
| 14 | Desk QPSK, narrow band | QPSK | 300 to 17000 | 8192, 170.7 | 10 | 202752, 4.224 | 2816 | 11 | `qpsk-full-g171` (uplink, `UP2`) |
| 15 | Desk 16-QAM, narrow band | 16-QAM | 300 to 17000 | 8192, 170.7 | 10 | 202752, 4.224 | 5888 | 23 | `16qam-full-g171` (uplink, `UP2`) |
| 16 | Desk 16-QAM, narrow band, fast | 16-QAM | 300 to 17000 | 4096, 85.3 | 15 | 215040, 4.480 | 12032 | 47 | none (seven signals, below) |
| 17 | Desk QPSK, narrow band, short | QPSK | 300 to 17000 | 4096, 85.3 | 3 | 67584, 1.408 | 768 | 3 | none (short signals, below) |
| 18 | Desk 16-QAM, narrow band, short | 16-QAM | 300 to 17000 | 4096, 85.3 | 4 | 79872, 1.664 | 3072 | 12 | none (short signals, below) |

The codec accepted every geometry as specified. Identity digests are in
`Tests/Fixtures/profiles/cyrinx_profiles_v2.json`, computed outside the C library by
`scratch/hw20k/desk_profile_identities.py` (`verify` recomputes and compares).

## The receiver

`cyrinx_receiver_t` names it:

- `CYRINX_RECEIVER_RELEASED_V1 = 0`: the batch receiver as released, automatic two-input
  selection (`auto_v1`) with the released pilot timing fit.
- `CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1 = 1`:
  1. The clock offset is estimated on the synchronization (primary) channel from the frame's
     two training symbols: a clock offset slides the second symbol against the first, which is
     a phase ramp across frequency in the ratio of their channel estimates, and the slide that
     best explains it is found by search. The search bound is +/-150 ppm: consumer audio clocks
     are specified to about +/-50 ppm each, so two devices can differ by about 100, and 150 is
     the bound the research decoder used for the results this receiver was promoted on.
  2. A second estimate is taken on the capture as corrected by the first and added to it. If
     that has not settled (a last step over 5 ppm, or under 0.7 of the training energy explained),
     the device may be moving: carrying it at speed v stretches the frame by v / c, 2900 ppm per
     m/s. The search then starts again at +/-1000 ppm for up to six passes, and its result is used
     only if it explains at least 0.05 more of the training energy.
  3. Every channel is resampled by the total from its original samples (Kaiser-windowed sinc,
     128 taps, beta 5, 1024 phases). Below 0.05 ppm nothing is resampled.
  4. The released automatic two-input selection and demodulation run with a coherent pilot
     timing fit in place of the released fit: starting from the released estimate, it searches
     for the per-symbol timing slope at which all pilots add up in phase.
  5. Each symbol's mean pilot error, a quarter of what decides how far its tones are trusted, is
     taken with outliers limited: one pilot adds at most 8 times the symbol's median error, or 1
     if that is more. Phone speakers put out almost nothing near the top of profiles 11 to 13, and
     a single dead tone there could otherwise make the whole symbol untrusted. The error of nearby
     pilots, the other three quarters, is not limited. Added on 2026-12-24
     ([results](research/dead-tones-2026-12-24.md)).
  6. With two microphones, a frame still missing blocks is decoded again from the second one
     alone, with its own timing and clock offset, and the missing blocks that pass their check
     there are added if it is the same frame: it starts at the same place, to within 1,024
     samples, and the blocks that both decodes read are identical, with at least one to compare
     if the first decode read any. The automatic selection chooses between the first and both,
     so a first microphone that turned noisy after the training symbols used to cost the whole
     frame. The reported error and selection stay those of the first decode. Added on 2026-12-24
     ([results](research/second-microphone-2026-12-24.md)).

  A capture with no frame to estimate from is demodulated as given. No single estimate leaves
  its search bound, and the coherent search never moves more than pi / pilot_every from the
  released estimate, where slopes would agree on every pilot and differ between them (both
  found in review and fixed before merge, with regression tests in
  `scratch/garage/test_desk_receiver.py`).

- `CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL = 2`: no profile names it. The clock-corrected
  receiver runs first. If blocks are missing, the frame is decoded again with a channel estimated
  for every symbol, so echoes that change during the frame can be followed. Blocks already verified
  are kept, so it never reads fewer. To use it, set the profile's `receiver`, recompute its identity
  with `cyrinx_profile_v2_compute_identity`, and decode with that copy; the sender needs no change.
  On 546 retained frames, where no device was moved on purpose, it read 424 whole against 290. A
  frame it has to work on takes seconds of CPU and tens of megabytes. The method, the results and
  their limits are in [`scratch/moving`](../scratch/moving/README.md). The
  live link goes on with this receiver, within a fixed amount of work, when a frame of profile 14 or 17
  arrives with blocks missing.

The code is `Sources/CCyrinx/cyrinx_bulk.c`, moved unchanged from the research decoder
`scratch/garage/clock_offset.c`, which is now a thin wrapper over it. The receiver is an
argument of the internal demodulation function, chosen per decode; nothing in the decode path
is process-wide state. Receiver 0 leaves every existing result bit-identical: the golden
vectors, the released-waveform pins and the replay fixtures pass unchanged.

On this Mac (M4, `-O2`) a clock-corrected decode of one 4.2 s frame took about 0.08 s with one
microphone and 0.11 s with two, against 0.03 s for the released receiver.

Those times are from before the 2026-12-24 speedup. It gave the same payloads, block validity and
microphone choice on 168 simulated frames, with error measures equal to about one part in 10^15,
in a half to a third of the CPU time on x86-64 Linux; see
[`scratch/decoder_bench`](../scratch/decoder_bench/README.md) to repeat the comparison. Since then
"bit for bit" above holds for decoded results, not for every intermediate value.

## How the profile type carries it

- `cyrinx_profile_v2_t.reserved0` is now `receiver`, at the same offset; the structure is still
  136 bytes. It was required to be zero, so every profile made before this change has the
  released receiver. Validation rejects a receiver the library does not implement.
- Identity: a profile whose receiver is not the released one uses a third serialization, the
  domain `cyrinx-profile-identity-v3`, the v1 identity fields, then the scrambler mode and the
  receiver as big-endian 32-bit values (110 bytes). Otherwise the scrambler rule applies as
  before (v2 stream if scrambled, v1 stream if not), so profiles 1 to 10 keep their streams and
  digests. A new domain was chosen over appending to the v2 stream so that each domain has one
  fixed length and meaning, and no profile's stream is a prefix of another's under the same
  domain.
- Views: `cyrinx_profile_get_count` (5) and `cyrinx_profile_v2_get_count` (10) and their
  lookups return exactly what they did. A third view, `cyrinx_profile_v2_get_count_all`,
  `cyrinx_profile_v2_get_by_index_all` and `cyrinx_profile_v2_get_by_id_all`, holds all
  eighteen, with the v2 view as its first ten. A consumer compiled against the header from
  before this change still enumerates the ten it knew and does not find 11 to 18
  (`Tests/CV1HeaderConsumer/consumer_v2.c`).
- `cyrinx_batch_decode_v2` decodes with the profile's receiver. Encoding does not depend on it.
  The streaming transmitter (`cyrinx_stream_tx`) accepts every profile in the whole registry.
- The API inventory keeps `cyrinx_profile_v2.reserved0` as a reviewed removal: source that names
  it must name `receiver` instead; binaries are unaffected.
- Swift: `BatchPHY.Profile.receiver`, `isClockCorrected`, and `allRegistered()` (eighteen);
  `Profile(id:)` finds every registered profile; `registered()` and
  `registeredIncludingScrambled()` keep their five and ten.
- Kotlin/JNI probe: `everyProfileID()` lists eighteen beside the earlier five and ten, and the
  registry round trip covers all eighteen.

## Evidence

### A device moving at a steady speed (simulated)

The wider search was added on 2026-12-24. SIMULATED, with the random rooms of the synthetic channel
(`scratch/sim`), still echoes and the whole frame stretched by a steady movement; profiles 12, 14 and
15, 18 to 21 frames a row, streaming and batch receivers alike. Share of blocks verified:

| Speed | Stretch | Before | With the wider search |
|---:|---:|---:|---:|
| 0, clocks up to 60 ppm apart | | 0.995 | 0.995, the same error measure on every frame |
| 10 cm/s | 300 ppm | 0.99 | 0.99 |
| 17 cm/s | 500 ppm | 0 | 0.99 |
| 34 cm/s | 1000 ppm | 0 | 0.999 |
| 69 cm/s | 2000 ppm | 0 | 0.89 |
| 1.2 m/s | 3500 ppm | 0 | 0.16 |

A capture that needs the wider search takes about twice as long to decode. This covers only
movement that stretches the whole frame alike. Echoes that change length by different amounts, as they
do around a hand-held device, are a separate problem that this does not solve. No moving device has
been recorded yet.

### Digital loopback through a synthetic desk channel

`swift test --filter CyrinxDeskReceiverTests` (also on the Accelerate backend through
`./scripts/test-accelerate.sh`). Each frame carries a seeded random payload and passes through
a channel written in the test, independent of the library's resampler: 48 echo arrivals at 1
to 30 ms with amplitude 0.2 exp(-delay / 10 ms) and random sign, then a clock offset (the
capture reads the transmission at times i (1 + ppm 1e-6), windowed sinc over 64 taps), then
white noise 25 dB below the frame's power. The clock-corrected receiver is required to verify
every block; the released receiver decodes the same capture through the same profile restamped
with the released receiver, and its result is printed, not asserted. Verified blocks:

| ID | Receiver | 0 ppm | +8 | -8 | +30 | -30 | +60 | -60 |
|---:|---|---|---|---|---|---|---|---|
| 11 | clock-corrected | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 |
| 11 | released | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 | 21/21 |
| 12 | clock-corrected | 42/42 | 42/42 | 42/42 | 42/42 | 42/42 | 42/42 | 42/42 |
| 12 | released | 42/42 | 42/42 | 42/42 | 42/42 | 42/42 | 16/42 | 4/42 |
| 13 | clock-corrected | 32/32 | 32/32 | 32/32 | 32/32 | 32/32 | 32/32 | 32/32 |
| 13 | released | 32/32 | 32/32 | 32/32 | 32/32 | 32/32 | 0/32 | 0/32 |
| 14 | clock-corrected | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 |
| 14 | released | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 | 11/11 |
| 15 | clock-corrected | 23/23 | 23/23 | 23/23 | 23/23 | 23/23 | 23/23 | 23/23 |
| 15 | released | 23/23 | 23/23 | 23/23 | 21/23 | 23/23 | 22/23 | 23/23 |
| 16 | clock-corrected | 47/47 | 47/47 | 47/47 | 47/47 | 47/47 | 47/47 | 47/47 |
| 16 | released | 47/47 | 47/47 | 47/47 | 47/47 | 47/47 | 34/47 | 31/47 |

In this channel the released receiver lost blocks less often than expected: at 30 ppm only on
profile 15 (2 blocks at +30), and at 60 ppm on the 16-QAM profiles. The QPSK profiles did not
lose a block at any offset. The channel's echo ends well inside every desk profile's guard, so
these figures measure the clock offset and noise, not the echo; on air the two receivers also
differ in the pilot fit, which the 2026-11-10 captures showed matters most at low SNR
([pilot-fit research](research/pilot-fit-and-blind-clock-correction-2026-11-10.md)).

The batch replay (`scripts/check-batch-replay.py`) carries one capture of profile 13 made by the
Python reference modem through its own channel of the same kind with a 45 ppm offset
(`scratch/hw20k/desk_replay_capture.py`, `Tests/Fixtures/conformance/registered-13-clock-offset.f32`).
C, Swift and Kotlin/JNI each look profile 13 up by ID and recover all 32 blocks with the
transmitted bytes on both FFT backends and under the sanitizers. The released receiver
recovers 23 of 32 from the same capture (`replayFixtureNeedsTheClockCorrectedReceiver`).

### Retained recordings from 2026-11-30

`scratch/garage/desk_retained_replay.py` (and its test, `test_desk_retained_replay.py`, which
runs only when `CYRINX_RETAINED_REPLAY=1` is set, since `./scripts/test-research.sh` must pass
on a checkout without the archive) replays the ladder captures retained in
`~/dev/cyrinx-artifacts/garage/` through the promoted receiver, as the batch decoder reaches
it, with the scrambler off because those frames were sent unscrambled. This is retained-replay
evidence, not a fresh over-the-air run. "Research" is what the ladder's research decoder
recorded that night; "released" is what the shipped decoder recorded live on microphone 0.

| Recording | Cell (profile) | Microphones | Promoted | Research | Released |
|---|---|---|---:|---:|---:|
| Moto 20 cm, downlink | `qpsk-full-g85` (11) | 0 / 1 / both, sync 0 / both, sync 1 | 42 / 42 / 42 / 42 of 42 | 42 / 42 / 42 / 42 | 42 |
| Moto 20 cm, downlink | `16qam-full-g85` (12) | same | 84 / 84 / 84 / 84 of 84 | 84 / 84 / 84 / 84 | 84 |
| Moto 20 cm, downlink | `16qam-full-g171` (13) | same | 64 / 64 / 64 / 64 of 64 | 64 / 64 / 64 / 64 | 64 |
| Pixel 63 cm, downlink | `qpsk-full-g85` (11) | same | 35 / 41 / 42 / 42 of 42 | 35 / 41 / 42 / 42 | 0 |
| Pixel 63 cm, downlink | `16qam-full-g85` (12) | same | 0 / 3 / 84 / 84 of 84 | 0 / 5 / 84 / 84 | 0 |
| Pixel 63 cm, downlink | `16qam-full-g171` (13) | same | 51 / 48 / 64 / 64 of 64 | 51 / 48 / 64 / 64 | 0 |
| Moto 20 cm, uplink | `qpsk-full-g171` (14) | Mac microphone | 22 of 22 | 22 | 22 |
| Moto 20 cm, uplink | `16qam-full-g171` (15) | Mac microphone | 46 of 46 | 46 | 45 |
| Pixel 63 cm, uplink | `qpsk-full-g171` (14) | Mac microphone | 22 of 22 | 22 | 10 |
| Pixel 63 cm, uplink | `16qam-full-g171` (15) | Mac microphone | 44 of 46 | 44 | 0 |

The promoted receiver matches the research decoder in every cell but one: the Pixel's
microphone 1 alone on `16qam-full-g85`, 3 of 84 against 5 of 84. The research decoder combined
two microphones by maximal ratio and the promoted one uses the automatic selection; with both
microphones the results agree. The single-microphone difference is in a cell where neither
recovers a usable frame, and it was not investigated further.

## Over the air

On 2026-12-01, on the branch `integration/launch-push` (which merged this work with the
unmerged streaming receiver and audio adapters), profile 12 went from the Mac to both phones and
profile 14 from both phones to the Mac, three frames each way, each frame whole (docs/research/desk-distance-2026-11-30.md, "The first on-device transfers").
That was a smoke test of that combination, and it did not use the screen below. The streaming
receiver and audio adapters have since merged, and the
[cold-start study](research/cold-start-matrix-2026-12-02.md) repeated both profiles from `main`.

On 2026-12-01, between about 01:50 and 02:38 PST, the screen below was run from this change's
commit 61a05da for candidates 11, 12 and 13, with both phones where they lay (Moto G about
20 cm and Pixel 7a about 63 cm by acoustic ranging on 2026-11-30, not measured by hand; Mac
output at the level left from the earlier runs, recorded in each `trial.json`). The screen
passed each time:

| Profile | Moto G, four frames | Pixel 7a, four frames |
|---|---|---|
| 11 | 21/21 each | 21/21 each |
| 12 | 42/42 each | 42, 41, 42, 42 of 42 |
| 13 | 32/32 each | 32/32 each |

Both records were in block 0 on both phones for every candidate, and every valid block was
byte-verified. The one lost block was in record A on the Pixel. The archives are
`desk-air-20261201-11`, `-12` and `-13` under `~/dev/cyrinx-artifacts/garage/`. The decoder
those runs used is on `main` (#132, #137); the screen script is this change's. Profiles 14 and
15 are phone-to-Mac geometries and this screen does not send them; of the two, only profile 14
was carried phone to Mac, in the streaming smoke runs recorded in
[the desk-distance research](research/desk-distance-2026-11-30.md).

### Seven signals between two phones, 2026-12-24

One recording held seven signals, three times each in changing order, with a synchronization burst
before every frame. It was played twice in each direction between the Pixel 7a and the Moto G in the
garage: neither moved, both at full volume, their distance not measured. All seven use the band 300 to 17000 Hz,
8192-point symbols and a pilot every 8 bins. Decoded afterwards on a computer with the clock-corrected
receiver; blocks read of blocks sent, no wrong block anywhere. "Bytes a second" counts 248 bytes a
block over the frame alone, without turns, waits or receipts.

| Signal | Bytes a second | Pixel to Moto (one microphone) | Moto to Pixel (both microphones) |
|---|---:|---:|---:|
| QPSK 1/2, guard 171 ms (profile 14) | 646 | 66 of 66 | 66 of 66 |
| 16-QAM 1/2, guard 171 ms (profile 15) | 1350 | 138 of 138 | 138 of 138 |
| 16-QAM 1/2, guard 85 ms | 1937 | 186 of 186 | 186 of 186 |
| 16-QAM 2/3, guard 85 ms, 15 symbols (profile 16) | 2602 | 282 of 282 | 282 of 282 |
| 16-QAM 3/4, guard 85 ms | 2875 | 275 of 276 | 276 of 276 |
| 64-QAM 1/2, guard 85 ms | 2875 | 276 of 276 | 276 of 276 |
| 16-QAM 3/4, guard 43 ms | 3611 | 343 of 384 | 353 of 384 |

One of the Pixel's microphones alone was not always enough. Blocks read, microphone 0 and microphone 1
together: 132 of 132 for profile 14, 440 of 564 for profile 16 (242 and 198 of 282) and 217 of 552 for
64-QAM 1/2. So 64-QAM is a tenth faster and also lost nothing with both, but is closer to its limit;
that is why profile 16 was registered and not 64-QAM. This is one room, one placement and two
phones. The recordings are in `~/dev/cyrinx-artifacts/garage/rungs-20261224/`.

### Short signals between the same two phones, 2026-12-24

The same evening's second recording held ten signals, five times each in changing order, played twice in
each direction, with everything else as above. All use the band 300 to 17000 Hz, and all but profile 14 a
guard of 85 ms. Seconds are the length of one frame.

| Signal | Seconds | Blocks a frame | Pixel to Moto (one microphone) | Moto to Pixel (both microphones) |
|---|---:|---:|---:|---:|
| QPSK 1/2, 1 symbol | 0.90 | 1 | 10 of 10 | 10 of 10 |
| QPSK 1/2, 3 symbols (profile 17) | 1.41 | 3 | 27 of 30 | 30 of 30 |
| 16-QAM 1/2, 2 symbols | 1.15 | 4 | 36 of 40 | 40 of 40 |
| 16-QAM 1/2, 3 symbols | 1.41 | 7 | 70 of 70 | 70 of 70 |
| 16-QAM 2/3, 1 symbol | 0.90 | 3 | 30 of 30 | 30 of 30 |
| 16-QAM 2/3, 2 symbols | 1.15 | 6 | 60 of 60 | 60 of 60 |
| 16-QAM 2/3, 4 symbols (profile 18) | 1.66 | 12 | 120 of 120 | 120 of 120 |
| 16-QAM 2/3, 6 symbols | 2.18 | 19 | 189 of 190 | 190 of 190 |
| profile 14 | 4.22 | 11 | 110 of 110 | 110 of 110 |
| profile 16 | 4.48 | 47 | 470 of 470 | 470 of 470 |

No block was read wrongly. The 3 and 4 blocks lost in the second and third rows were one whole frame
each, under about four seconds of outside noise as loud as the signal. With one of the Pixel's
microphones at a time, profile 17 still read 60 of 60, profile 18 189 of 240 and profile 16 650 of
940.

Which two to register was decided by simulated time until the last block had arrived, repairs and 1.7
seconds of turn-taking a round included (SIMULATED, 147 rooms with the phones 1 cm to a few metres
apart, some moving): 3 blocks took 3.6 seconds with profile 17 and 6.0 with profile 14; 12 blocks took 8.0
with profile 18 where the path measured 15 dB or more, and 12.3 with profile 14 alone. That was an
exploratory comparison; its script and results are not in this repository, so take it as the reason
for the choice and not as evidence. The recordings are in
`~/dev/cyrinx-artifacts/garage/short-rungs-20261224/`.

Afterwards the four were compared in 100 simulated rooms that had not been used for choosing them
(SIMULATED, seeds 52000 to 52099 of `scratch/sim`, one microphone / two microphones). Whole frames of 100:

| Profile | Still | Held in a hand | Moving at 3 cm/s |
|---|---:|---:|---:|
| 14 | 99 / 100 | 56 / 80 | 43 / 76 |
| 16 | 58 / 76 | 22 / 32 | 8 / 18 |
| 17 | 96 / 100 | 78 / 96 | 47 / 72 |
| 18 | 61 / 79 | 30 / 52 | 10 / 21 |

So 18 needs a good path, as 16 does. No block was wrong in these 2,400 frames.

### The screen

`scratch/garage/scrambler_air_screen.py` now screens a desk profile too. A desk profile has no
unscrambled parent, so a run sends four frames on the candidate: a dense control, two 128-byte
records, a dense control. Each phone's capture is cut at the schedule and decoded through
`cyrinx_batch_decode_v2`, with both microphones when the phone records two. A pass needs two
phones, every control in full, and both records in block 0:

```sh
.venv/bin/python scratch/garage/scrambler_air_screen.py record \
  ~/dev/cyrinx-artifacts/garage/desk-air-20261201-13 --candidate 13 \
  --serial <MOTO_SERIAL> --serial <PIXEL_SERIAL>
```

## Limits and open items

- The clock offset a decode estimated is not reported: the batch result has no field for it.
- No desk profile is qualified; all eight are experimental until the ROADMAP's qualification
  criteria are met. Passing the screen above, once, at one desk, for profiles 11 to 13, is not
  qualification, and profiles 14 to 18 have not been screened.
- The Android and iOS test apps accept desk profiles in their streaming commands, which use the C
  receiver. Their older one-shot commands have demodulators of their own and do not. Profiles 16 to
  18 have been decoded only on a computer, from recordings.
- The synthetic channel's echo stays inside the guard, so it does not measure what the long
  guard buys. On 2026-11-30 only profiles 2 and 7 were sent over the air; what longer guards buy
  over profiles 1 to 10 as a group has not been measured.

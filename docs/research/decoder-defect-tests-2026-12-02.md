# Decoder defect tests, 2026-12-02

Status: digital tests of four defects an outside reviewer claimed in the 2026-12-02 strategy review
(`docs/reviews/strategy-2026-12-02/`, Gemini review section 2 ranks 3, 4, 7 and 8; Codex review section
2 rank 2). The reviewer could not run anything; each claim was treated as a hypothesis until a test
failed. Everything here is simulation or replay of recordings made earlier; none of it is new
over-the-air evidence. Written 2026-12-02 by an agent.

## In plain English

- **A loud echo can make the receiver line up late (reproduced, fix waiting on the owner).** The
  receiver finds where a frame starts from the loudest copy of its opening chirp. When an echo is
  louder than the sound that came straight from the speaker, the receiver lined up on the echo,
  and every symbol then picked up a piece of the next one. In a digital test the reviewer's example
  decoded 0 of 32 blocks even though the echo was well inside the guard interval meant to absorb
  it. A fix lines up on the earliest copy that is at least about a third as loud as the loudest
  and clearly above the noise. It recovers every simulated case inside the guard where the direct
  sound is at least 0.4 of the echo. It also changes results on the retained recordings from the
  Pixel 7a across the desk, all for the better (lower error everywhere, one more block on one
  frame, checked against the bytes sent). Because it changes results on real recordings, it waits
  for the owner (pull request #231).
- **A dead first microphone lost the frame (reproduced; fix in pull request #238).** With two
  microphones, the receiver synchronized on the first one only and chose between the first alone
  and both combined, never the second alone. A frame that only the second microphone heard was
  lost. Pull request #238 makes the receiver also try synchronizing on the second microphone and
  keep that result when its known pilot tones fit clearly better, and say so in the result; a
  decoder without that change still loses such a frame.
- **The chirp's own echo spills into the first training symbol (reproduced, small; issue filed).** The
  silence after the opening chirp is the same 43 ms for every profile. In a simulated reverberant
  room the chirp's echo does reach the first of the two training symbols far more than the
  second. It inflates the receiver's noise estimate by about 2 to 3 dB and moves the clock-offset
  estimate by under half a part per million. Blocks were lost only in the harshest simulated room.
  Profiles are fixed on the wire, so the remedy is proposed for a future profile.
- **The self-echo gate (mechanism reproduced digitally; no failure shown; issue filed).** The live
  link ignores its own transmissions for 200 ms beyond what it handed to the audio device. Its own
  frames are recognized however late they come back, because the check covers the whole
  four-second frame. But its "is someone else transmitting?" check does mistake its own late echo
  for another device when its audio comes out 200 ms or more after it is handed over, and then
  holds the channel busy for a frame's length. That did not delay or break anything in the
  simulated exchanges tried. Whether real phones are that late is not known: the 321 and 342 ms
  figures in the gate-evidence note are output buffer capacities, not measured playout delay.
- **Not tested here:** anything over the air, and the Mac's left-plus-right speaker comb filtering
  (the code path is recorded below).

## Claim 1: late lock on a stronger reflection

**Claimed.** The bulk decoder places its FFT window from the strongest matched-filter peak minus 24
samples; a reflection stronger than the direct path puts the window late, the next symbol leaks
in, and the frame fails even with a guard far longer than the delay.

**What the code did.** Coarse synchronization took the strongest chirp correlation
(`cyrinx_matched_filter`), fine synchronization the strongest correlation with the first training
symbol within 400 samples of where the coarse result put it, then backed off 24 samples
(`cyrinx_bulk_demod_impl` and the clock estimator's copy in `cyrinx_clock_locate`). The streaming
receiver anchored its decode window 256 samples before the strongest chirp correlation within 512
lags of the detection. The control receiver also times each channel from its largest correlation
in a window around detection; it was not tested here.

**Test.** `Tests/CyrinxTests/CyrinxReflectionLockTests.swift`: a noiseless frame through two taps,
the direct path (gain a0) at lag 0 and 1.0 at the lag. Also a sweep harness over the registered
profiles (exploratory C program, numbers below).

**Result on `main`** (verified blocks):

| Profile (guard, samples) | a0 | 50 | 100 | 200 | 400 | 1000 | 2000 | 4000 |
|---|---|---|---|---|---|---|---|---|
| 2 (240) | 0.8 | 0/75 | 0/75 | 0/75 | beyond guard | | | |
| 11 (4096) | 0.95 | 21/21 | 21/21 | 21/21 | 21/21 | 5/21 | 0/21 | 0/21 |
| 12 (4096) | 0.8 | 42/42 | 42/42 | 42/42 | 39/42 | 0/42 | 0/42 | 0/42 |
| 13 (8192) | 0.8 | 32/32 | 32/32 | 32/32 | 26/32 | 0/32 | 0/32 | 0/32 |
| 13 (8192) | 0.95 | 32/32 | 32/32 | 19/32 | 0/32 | 0/32 | 0/32 | 0/32 |

The control, the reflection the weaker one (direct 1.0, reflection 0.8 or 0.95), recovered every
block at every lag inside the guard on all four profiles. The streaming receiver failed the same
way, and also at lags between 256 and 512 samples, where its window cut off the direct path.

**Fix (pull request #231, open for the owner).** From the strongest peak, look back for the
earliest local maximum at least 0.35 of it and at least 8 times the median correlation over the
look-back, more than 24 samples earlier; the 24-sample back-off is kept. The look-back is one guard
length on the chirp and the fine window on the training symbol. The streaming receiver applies the
same fraction within its 512-lag search, and requires the candidate's normalized correlation to
pass its detection threshold. With the fix every case above with a0 of 0.4 or more and a lag inside
the guard recovers every block; a0 of 0.3 at lag 8000 on profile 13 recovers 31 of 32. A direct
path weaker than 0.35 of the reflection is not taken. Review found that a direct path starting at
the capture's very first sample was outside the look-back; it is included now, with a test.

**Effect on the retained recordings.** The full replay (462 results, the retained over-the-air
captures in `~/dev/cyrinx-artifacts/garage` included) changes seven fixtures, all on the Pixel 7a:

| Fixture | Blocks before | after | EVM before | after |
|---|---:|---:|---:|---:|
| `pixel-behind-monitor-control` (profile 2) | 0/4 | 0/4 | 1.228 | 1.223 |
| `desk-air-p11-pixel-control` | 21/21 | 21/21 | 0.299 | 0.253 |
| `desk-air-p11-pixel-record` | 21/21 | 21/21 | 0.296 | 0.262 |
| `desk-air-p12-pixel-control` | 42/42 | 42/42 | 0.307 | 0.265 |
| `desk-air-p12-pixel-record` | 41/42 | 42/42 | 0.309 | 0.266 |
| `desk-air-p13-pixel-control` | 32/32 | 32/32 | 0.231 | 0.143 |
| `desk-air-p13-pixel-record` | 32/32 | 32/32 | 0.222 | 0.133 |

The newly recovered block was checked against the transmitted bytes. On each of these six desk
captures the chirp correlation has an arrival 454 to 488 samples (9.5 to 10 ms) before the strongest,
at 0.49 to 0.65 of its height; the Moto G captures have none. Which physical path that is was not
established. The fraction 0.35 was chosen with these captures in view (0.5 took five of the six and
moved `pixel-behind-monitor-control`'s EVM to 1.500), so this corpus is not independent evidence for
the threshold.

**Negative controls.** The new tests fail on `main` (commit `745da94` of #231); without the noise
floor the existing test `frameFaintOnPrimaryIsFoundOnSecondary` fails (a noise lag of a -14 dB
primary reached half the peak); 144 noisy decodes with the direct path strongest are byte-identical
to `main`.

## Claim 2: dead or weaker primary microphone (issue #143)

**Claimed.** Synchronization and clock estimation use channel 0 only, and the choices are primary
alone and both combined, never secondary alone, so a frame only channel 1 carries is lost.

**Confirmed in code.** `cyrinx_bulk_demod_impl` synchronizes on its first input; the clock-corrected
receiver estimates the offset on it; `cyrinx_select_auto_v1_receiver` scores primary and MRC only.

**Test.** `Tests/CyrinxTests/CyrinxSecondaryMicrophoneTests.swift`: profile 8 (released receiver) and
13 (clock-corrected), the secondary carrying the frame with noise 30 dB down, the primary silent,
noise only, attenuated 20 or 40 dB, or delayed; channels swapped; a stream-receiver case.

**Result on `main`.** Profile 8: primary silent or noise only, 0 of 107 blocks; primary -40 dB with
the secondary 100 samples late, 0 of 107. Profile 13: primary noise only, a decode error. Profile 13
with a silent primary decoded, because a window timed on silence started early but inside its 8192
guard. Swapping channels changed the result. The streaming receiver delivered the frame with no
valid block. Attenuated primaries (-20, -40 dB) decoded through the combined path.

**Fix (pull request #238).** With two inputs the decoder decodes twice, synchronized on each input in turn (the second
run swaps the inputs), each run choosing alone-or-combined as released. The second run's result is
kept only when the held-out pilot error of the path it chose is below 0.95 of the first's (the same
margin the released policy asks of combining over the primary), or the first found no frame.
Otherwise every output is the first run's. A kept second decode reports receiver
`CYRINX_BULK_DIVERSITY_SECONDARY` (2) with reason `CYRINX_BULK_AUTO_REASON_SECONDARY_IMPROVED` (7), or
`CYRINX_BULK_DIVERSITY_MRC` with `CYRINX_BULK_AUTO_REASON_MRC_ON_SECONDARY_IMPROVED` (8). All the cases
above then recover every block. A two-channel decode costs about twice as much.

**Effect on the retained recordings.** None: the full replay (462 results, the retained two-microphone
desk captures included) and the digital replay (316) are unchanged. Pull request #238.

**Negative control.** The tests fail on `main` with only the new constants added (commit `4505e3f` of
#238): profile 8 with a silent or noise-only primary 0 of 107, the weak-primary-and-late-secondary case
0 of 107, profile 13 with a noise-only primary a decode error, the swapped-channel and streaming cases.

## Claim 3: chirp tail into the first training symbol

**Claimed.** The 2048-sample gap after the chirp is the same for every profile, so in a reverberant
room the chirp's tail corrupts the first training symbol more than the second, biasing the clock
and noise estimates taken from them.

**Test.** An exploratory C program (not committed; method here): registered profiles 11 and 13,
noiseless, through a direct tap plus an exponentially decaying Gaussian tail starting at 1 ms
(RT60 0.3, 0.5, 0.8 s; reverberant energy equal to the direct path, or 6 dB above it), against the
same capture with the chirp's own response removed from the first training symbol on (what an
unlimited gap would give). Six frames per cell.

**Result.**

| Profile | RT60 | Reverberant vs direct | Chirp tail in symbol 0 / symbol 1 | Noise estimate, as sent / tail removed | Blocks, as sent / tail removed |
|---|---|---|---|---|---|
| 11 | 0.3 s | 0 dB | -30.6 / -82.7 dB | -26.8 / -27.8 dB (one frame) | 21 / 21 of 21 |
| 11 | 0.5 s | 0 dB | -18.5 / -49.2 dB | -17.2 / -19.3 dB | 126 / 126 of 126 |
| 11 | 0.8 s | 0 dB | -11.5 / -30.7 dB | -11.3 / -14.4 dB | 125 / 122 of 126 |
| 11 | 0.8 s | +6 dB | -9.3 / -28.7 dB | -9.2 / -12.3 dB | 100 / 112 of 126 |
| 13 | 0.5 s | 0 dB | -28.9 / -69.7 dB | -27.5 / -29.6 dB | 192 / 192 of 192 |
| 13 | 0.8 s | 0 dB | -18.0 / -43.5 dB | -17.7 / -20.8 dB | 192 / 192 of 192 |
| 13 | 0.8 s | +6 dB | -15.9 / -41.5 dB | -15.6 / -18.7 dB | 184 / 190 of 192 |

The tail energy is relative to the training symbol's own received energy; the noise estimate is
the decoder's mean |H0 - H1|^2 / 2 relative to the channel power. The clock-offset estimate (true
offset 0) moved by less than 0.5 ppm between the two variants, with no consistent sign.

**Disposition.** The mechanism is real and the asymmetry large, but the effect on decoding is small
and appears only at RT60 0.8 s with a reverberant field above the direct path. Registered profiles
are fixed on the wire; issue #235 proposes a gap of at least the guard length for a future
profile, or a noise estimate that does not depend on what precedes the first training symbol.

## Claim 4: self-echo gate shorter than playout delay

**Claimed.** The live link stops listening to itself for 200 ms after handing audio to the device;
Android output buffers of 321 and 342 ms mean a device hears its own transmission after the gate
reopens.

**What the margin is measured from.** Submission: `cyrinx_link.c` records each transmission on the
render clock, the count of samples `cyrinx_link_render` has handed out, and compares it with
positions on the capture clock, the count of samples pushed, as if both were one clock
(`self_gated`). Nothing in the link's API accepts a playout or capture timestamp. Two different
checks use it:

- Frame decodes (`handle_frame`): a decoded frame is dropped when it overlaps one of our own
  transmissions widened by the margin. A whole own frame heard up to a frame length late still
  overlaps, so a late echo of an own frame is dropped whatever the delay up to about four seconds.
- Carrier sense (`sense_carrier`): while the receiver is waiting for the rest of a frame, the link
  treats the channel as busy unless the *current* capture position is inside an own transmission
  widened by the margin. An own frame heard late keeps the receiver waiting until its end plus the
  receiver's 512-sample tail arrive, which is after the gate ends once the delay exceeds about 189
  ms (9600 - 512 samples).

**Test.** Exploratory runs (numbers below): one link alone, hearing its own output at gain 0.4
after a playout delay plus a 100 ms tail (five taps 20 ms apart, each half the last), for 60 s at
0, 100, 150, 200, 250 and 350 ms; and two links exchanging one 100-byte message each way with the
delay on both the own and the peer path, at 2, 150 and 350 ms. 321 and 342 ms are AudioTrack buffer
capacities when full, not measured playout delays, so the delays are hypothetical. The committed
guard, `Tests/CyrinxTests/CyrinxSelfEchoGateTests.swift`, is a shorter rerun: 30 s alone at 0, 150,
200 and 350 ms, requiring at least one transmission, every own frame dropped by position and none
reaching the sender-id check; and the exchange at 2 and 350 ms, requiring both messages delivered
byte for byte. It does not include the carrier-sense trace.

**Result.** Own frames dropped by the position gate: 5 of 5 at every delay; none reached the
sender-id check; no peer was ever reported. With a temporary trace at the carrier-sense transition
(not committed), carrier sense tripped on the link's own frame once per transmission at 200, 250 and
350 ms, about 250 ms after its own render ended, and never at 0, 100 or 150 ms. Each trip holds the
channel busy for a frame's airtime (about 4 s) and tells the engine the channel was active. In the
lone link this did not move any transmission (beacons were 11 to 14 s apart); in the exchange both
messages completed at every delay (78.9 s at 2 ms, 79.8 s at 150 ms, 81.0 s at 350 ms; the peer-path
delay grew too, so the difference is not attributed). No failure was shown.

**What would settle it on a device.** A measured loopback delay: the time from handing a frame to
the device to hearing it, on each phone, from a playback timestamp (Android `AudioTrack.getTimestamp`,
CoreAudio's render timestamp plus device and stream latency) or from a recording of the device's own
transmission. That needs a phone and is not done here.

**Fix options.** (a) Measured loopback: the link already decodes its own frames and drops them by
position, so it can measure the offset between an own frame's capture position and its render
position on the first one and widen the margin to cover it. Possible today without adapter
changes; the first transmission is not covered. (b) Reported playout position: Android's
`AudioTrack.getTimestamp` is read by the adapter's transmit stream for statistics
(`TransmitStream.kt`), not by the live link's render loop (`LiveLink.kt`), and the macOS bridge's
render callback receives an `AudioTimeStamp` it does not pass on; the C link has no call to accept
either. Not possible without a new link call and adapter work. Issue #236 records the proposal.

## Also recorded: the Mac plays the same audio from both speakers

`Sources/CCyrinxAudioBridge/cyrinx_audio_bridge.c` renders one mono signal and copies it into every
output channel the routing mask selects; the default routing is `.both`
(`Sources/Cyrinx/AppleAudio/StreamAudioRoute.swift`, `SpeakerRouting.default`), so by default both
speakers play identical audio. `.left` and `.right` are selectable, and the comment on that type
records that on 2026-11-30 one phone decoded from the right speaker alone and failed from the left.
The reviewer's comb-filter consequence was not tested.

## Not tested

- Anything over the air, or on a phone.
- The control (MFSK) receiver's timing rule against a stronger reflection; it also takes the
  largest correlation in a window.
- Claim 1 with noise and many reflections together, and claim 2 with real two-microphone captures
  beyond the retained replay fixtures.
- A matched-RMS chirp (claim 3), and Gemini's other ranks.

## Reproduce

- Claim 1, on the branch of pull request #231 (`fix/earliest-arrival-lock`):
  `swift test --filter CyrinxReflectionLockTests`, and `.venv/bin/python scripts/check-batch-replay.py`
  with the retained archive for the replay table (compare with the same command on `main`).
- Claim 2, on the branch of pull request #238 (`fix/secondary-microphone`), or on `main` once it is
  merged: `swift test --filter CyrinxSecondaryMicrophoneTests`.
- Claim 4, here: `swift test --filter CyrinxSelfEchoGateTests` (the shorter guard; the carrier-sense
  trace was a temporary `fprintf` in `sense_carrier` and is not in the repository).
- Claim 3 was measured with an exploratory C program that is not committed; its method is in that
  section.

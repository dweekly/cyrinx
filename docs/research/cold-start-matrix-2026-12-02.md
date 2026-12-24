# Cold starts and a device-pair matrix on one desk, 2026-12-02

## In plain English

Can two devices that have been sitting idle find each other by sound alone, and each send the
other one short text with a receipt, within 90 seconds? This records an unattended bench session
on the evening of 2026-12-02, using a Mac and two Android phones, in pairs, with the code exactly
as merged on `main`. The first series was 30 attempts. All 30 are counted below, with the stage at
which each failure happened, and every microphone that could be recorded was recorded throughout.

**23 of the 30 attempts passed.** A repeat of the series began after midnight and stopped early:
three attempts finished and passed, a fourth was cut off. Those are reported separately.

| Pair | Volume as found (Mac 94%, phones at maximum) | About half volume |
|---|---:|---:|
| Mac with Pixel 7a | 5 of 5 | **1 of 5** |
| Mac with Moto G | 5 of 5 | 4 of 5 |
| Pixel 7a with Moto G | 4 of 5 | 4 of 5 |

- **It is slow.** At the volume as found, half the receipts had arrived by about 70 seconds, for a
  few words each way. Each greeting, "your turn to speak" and receipt is sent as a full four-second
  burst of sound, and a completed exchange takes about thirteen bursts, the two texts included.
- **Three failures were only late.** Both texts arrived in time, but the last receipt came 0.8, 1.6
  or 6.6 seconds after the deadline.
- **The other four failures were the Mac with the Pixel at half volume.** In three, the Pixel heard
  the Mac within 12 seconds but the Mac never detected the Pixel, so they never connected. In the
  fourth, each first heard the other after more than 90 seconds; both texts then arrived, but only
  one receipt did. How much the room, noise at the Mac's microphone and the Pixel's lower volume each
  contributed is not known.
- **The phone pair needed one setting chosen by hand.** By default a phone listens for the format a
  Mac sends, not the one another phone sends (issue #230), so both phones were set to listen for the
  format they send. No attempt with both phones on their defaults was scored.
- **Two other ways to send the control messages were tried.** One that uses sequences of tones
  completed none of 20 exchanges, with the Mac under heavy load. In a separate test at full volume,
  bursts lasting under a second were all recovered, but by decoding recordings afterwards. They were
  not used in a live exchange or tried at lower volume.

**What this does not show:** any other room, any iPhone, two Macs together, a device that moves, or
a long transfer. The Mac was also running heavy unrelated work, which was not recorded attempt by
attempt, so whether it affected the 30 results is not known.

Everything here is **one room, one desk, one evening**, with the devices lying where they were
left on 2026-11-30. Adding device pairs widens the device axis only; it does not make this a
second room, and nothing here says how the link behaves anywhere else.

## Method, fixed before the first scored attempt

Written and committed before attempt A1 ran. Anything changed after that is marked as a change
with its time.

### Builds

- Commit: `3a7e0cd` (`main`, "Merge pull request #179"). The attempt script is new on this branch
  (`scratch/garage/cold_start.py`); no file under `Sources`, `Examples` or `Apps` differs from
  `main`, and each attempt records whether that is still true (`tree_dirty`).
- Mac: `cyrinx-air-link`, release build of that commit, SHA-256
  `dc7f75e86521178318233b5855a2394db35acd6e2656b35e2b6927fd48de3648` (each attempt rehashes the
  binary it ran).
- Android: the HIL app's debug build of that commit, `app-debug.apk` SHA-256
  `f130381536863e80a2da3e37c5c75b7e0a26003ac5a25c8ef0aba29159dfc0ef`, installed on both phones at
  18:38 PST. Each attempt records the installed APK's hash as read back from the phone.

### Devices and placement

| Name | Device | How it is driven |
|---|---|---|
| Mac | MacBook Pro (M4), built-in speakers (both) and built-in microphone (one channel as Core Audio presents it) | `cyrinx-air-link` with its defaults: transmit profile 12, receive profile 14 |
| Pixel | Pixel 7a, adb `38291JEHN00306`, Android 17 | HIL app `link` command, two microphones, `unprocessed` source, transmit 14, receive 12 |
| Moto | Moto G (2026), adb `ZT4226T9HB`, Android 16 | the same |

Nobody has moved a device since 2026-11-30, as far as anyone knows. Ranging on 2026-11-30 put the
Moto about 20 cm and the Pixel about 63 cm from the Mac. Distances measured tonight by acoustic
ranging are in the matrix section.

In the **phone pair** both phones transmit and receive profile 14. That is the one setting chosen
by hand: a phone's default receive profile is 12, the Mac's transmit profile, which reaches 23 kHz.
A shakedown with the Pixel sending 12 to the Moto left every frame at the Moto with damaged blocks
(below).

### What one attempt is

`scratch/garage/cold_start.py --pair P --label L`, holding the bench audio lock throughout:

1. Starts continuous recording at every microphone reachable without touching the link: the Mac's
   built-in microphone as a second Core Audio client, and each phone's two microphones through the
   HIL app's `rec_pcm` command, a second capture in the same app beside the link.
2. **Idle: 60 s with nothing played** by any device on the bench.
3. Starts both ends. Each end runs for at most 150 s and stays 45 s after it holds both its
   receipt and the peer's message (`--linger 45`, `linger_ms 45000`), because an end that stops
   while it owes the final acknowledgement makes its peer report a delivered message as failed
   (launch record, 2026-12-01).
4. Pulls every event log, summary, received message and recording, and builds one timeline of both
   ends on the host clock: Mac events by the time their line reached the script, phone events by
   the phone's sample clock from the host time of its `link begin` line (logcat epoch time
   corrected by a bracketed `date` offset, typically within 25 ms).

**Time zero** is the moment both ends were running (the later of the two start lines).
**Deadline: 90 s** from time zero.

**Score per direction X to Y: pass** when Y wrote out a message whose bytes equal, byte for byte,
the text X was told to send, and X reported `receipt-confirmed`, both at or before 90 s. **An
attempt passes when both directions pass.** Everything that happens up to the end of the run is
also recorded, so a late success shows as `late`, not as a pass.

**Failure stage** of a direction that did not pass, the first that applies:

| Stage | Rule |
|---|---|
| audio path | the sender handed nothing to its transmitter or rendered nothing, the receiver captured nothing, or the receiver's own raw recording is digital silence |
| acquisition/demodulation | the receiver decoded no frame from the peer and never found it (the live link cannot tell a frame it never found from one it could not decode; the recording can, offline) |
| demodulation | frames from the peer decoded with damaged blocks, and the message never completed |
| protocol | frames from the peer decoded, but no connection, no complete message, or no receipt |
| late | delivered with a receipt, after 90 s |

### Cells, order and counts

Five scored attempts per cell. Within a volume, attempts go round-robin across the pairs
(A1, B1, C1, A2, ...) so that slow drift in the room is spread across pairs.

| Cell | Pair | Volume | Attempts |
|---|---|---|---:|
| A | Mac with Pixel | as found: Mac output 94 %, unmuted; Pixel media 25 of 25 | 5 |
| B | Mac with Moto | as found: Mac 94 %; Moto media 15 of 15 | 5 |
| C | Pixel with Moto | as found: Pixel 25 of 25, Moto 15 of 15 | 5 |
| D | Mac with Pixel | lower: Mac 50 %, Pixel 13 of 25 | 5 |
| E | Mac with Moto | lower: Mac 50 %, Moto 8 of 15 | 5 |
| F | Pixel with Moto | lower: Pixel 13 of 25, Moto 8 of 15 | 5 |

Lower-volume settings are applied for the attempt and restored after it, and the restored value
is read back and recorded. The second block repeats every cell with the same script and order,
starting at least three hours after the first block ends.

### Not scored

Shakedown runs of the script, and one deliberately broken run, made before the method was
written. They are listed so that no attempt is hidden.

| Run | What | Result |
|---|---|---|
| `shakedown-mac-pixel-1` | 10 s idle, defaults | both directions delivered with receipts (receipts at 53.7 s and 71.4 s) |
| `broken-mac-pixel-rx13` | Pixel told to receive profile 13, which nobody sends | FAIL both ways, no receipt; Mac to Pixel `demodulation` (3 frames found, all damaged), Pixel to Mac `protocol` (the Mac found the Pixel, no connection). Shows the scorer reports a missing receipt as a failure |
| `shakedown-mac-moto-1` | 10 s idle, defaults | both directions delivered with receipts (52.9 s, 70.5 s) |
| `shakedown-pixel-moto-1` | Pixel sending 12, receiving 14; Moto defaults | FAIL: the Moto decoded 4 frames from the Pixel, every one with damaged blocks; the Pixel decoded 6 frames from the Moto undamaged; no connection |
| `shakedown-pixel-moto-2` | both phones 14 and 14 | both directions delivered with receipts (57.1 s, 75.6 s) |

All runs are retained under `~/dev/cyrinx-artifacts/garage/coldstart-20261202/`, one directory
per run named `<label>-<time>`, each holding `attempt.json` (every fact and the score),
`timeline.txt`, both ends' event logs and summaries, the received messages, `mac-mic.npy` (float32,
48 kHz) and `<phone>-mic.pcm` (16-bit stereo, 48 kHz), and a copy of the script that ran.

## Scoreboard

### Block 1, 18:57 to 21:02 PST

All 30 planned attempts ran. Every attempt used the same Mac binary and the same installed APK
(read back from each phone and equal to the built one), and no file under `Sources`, `Examples` or
`Apps` differed from `main`. Times are seconds from time zero.

| Cell | Pair | Volume | Passed by 90 s | Slowest receipt (s) | Failures |
|---|---|---|---:|---:|---|
| A | Mac with Pixel | as found | 5 of 5 | 73.5 | none |
| B | Mac with Moto | as found | 5 of 5 | 74.1 | none |
| C | Pixel with Moto | as found | 4 of 5 | 91.6 | moto->pixel: late |
| D | Mac with Pixel | lower | 1 of 5 | 140.6 | mac->pixel: protocol (peer heard, no connection); pixel->mac: acquisition/demodulation (no peer frame decoded); mac->pixel: protocol (peer heard, no connection); pixel->mac: demodulation (damaged blocks, message incomplete); mac->pixel: protocol (peer heard, no connection); pixel->mac: demodulation (damaged blocks, message incomplete); mac->pixel: protocol (delivered, no receipt at sender); pixel->mac: late |
| E | Mac with Moto | lower | 4 of 5 | 96.6 | mac->moto: late |
| F | Pixel with Moto | lower | 4 of 5 | 90.8 | pixel->moto: late |

Peer found at 4.9 to 35.2 s (median 14.6) and receipts at 51.0 to 91.6 s (median 69.5) at the
volume as found; at the lower volume, peer found at 5.4 to 104.0 s (median 16.8) and receipts at
51.4 to 140.6 s (median 72.1), counting only the receipts that arrived.

**Mac with Pixel at the lower volume is the one cell that mostly failed** (1 of 5). In D1, D2 and D3
the Pixel found the Mac within 12 s, and the Mac never decoded a whole frame from the Pixel. The
Pixel cannot connect without its own frames reaching the Mac, so the Mac-to-Pixel direction is
marked `protocol` by the rule above; its cause is the other direction. Offline, the batch decoder
of this commit run on the Mac's own continuous recording of D1 (`cold_start_offline.py`) finds
four of the Pixel's frames by their chirp, at a correlation about 70 times the median where full
volume gave about 450 (A1), and recovers no block from any of them. So that failure is at
demodulation, not acquisition. In D5 the frames got through after 104 s, too late. With the Mac at
50 % its own frames reached its own microphone about 13 dB lower than at 94 % (frame level over
one second, A1 against D1).

The other three failures (C3, E3, F2) are all **late**: every message arrived with its receipt,
the last of them at 90.8 to 96.6 s. In each, the first end to hear the other did so at 22.5 to
31.3 s, against a median of about 7 s in the attempts that passed. With the frame bearer every
control message is a 4-second frame, and the rest of the exchange took 63 to 69 s after that first
hearing, so a 90-second deadline leaves room for about one missed beacon (next section).

Per attempt:

| Attempt | Pair | Volume | Result | Direction | Found peer (s) | Connected (s) | Message in (s) | Receipt (s) | Stage | Archive |
|---|---|---|---|---|---:|---:|---:|---:|---|---|
| A1 | Mac with Pixel | as found | pass | mac->pixel | 7.4 | 21.0 | 61.2 | 70.5 | pass | `b1-A1-20261202-185745` |
| | | | | pixel->mac | 16.3 | 29.2 | 43.6 | 52.9 | pass |  |
| A2 | Mac with Pixel | as found | pass | mac->pixel | 15.9 | 28.4 | 42.4 | 51.7 | pass | `b1-A2-20261202-191001` |
| | | | | pixel->mac | 6.3 | 21.1 | 60.7 | 69.9 | pass |  |
| A3 | Mac with Pixel | as found | pass | mac->pixel | 18.9 | 31.4 | 45.4 | 54.7 | pass | `b1-A3-20261202-192216` |
| | | | | pixel->mac | 9.9 | 24.1 | 63.7 | 72.9 | pass |  |
| A4 | Mac with Pixel | as found | pass | mac->pixel | 19.5 | 31.9 | 46.0 | 55.3 | pass | `b1-A4-20261202-193432` |
| | | | | pixel->mac | 10.8 | 24.8 | 64.6 | 73.5 | pass |  |
| A5 | Mac with Pixel | as found | pass | mac->pixel | 17.0 | 29.4 | 43.4 | 52.8 | pass | `b1-A5-20261202-194650` |
| | | | | pixel->mac | 7.1 | 22.2 | 61.8 | 71.0 | pass |  |
| B1 | Mac with Moto | as found | pass | mac->moto | 15.1 | 27.6 | 41.7 | 51.0 | pass | `b1-B1-20261202-190148` |
| | | | | moto->mac | 5.8 | 20.2 | 59.8 | 69.1 | pass |  |
| B2 | Mac with Moto | as found | pass | mac->moto | 19.0 | 31.5 | 45.6 | 54.9 | pass | `b1-B2-20261202-191404` |
| | | | | moto->mac | 8.6 | 24.1 | 63.7 | 73.0 | pass |  |
| B3 | Mac with Moto | as found | pass | mac->moto | 19.8 | 32.3 | 46.4 | 55.8 | pass | `b1-B3-20261202-192618` |
| | | | | moto->mac | 7.6 | 24.9 | 64.5 | 73.7 | pass |  |
| B4 | Mac with Moto | as found | pass | mac->moto | 18.4 | 30.9 | 45.0 | 54.5 | pass | `b1-B4-20261202-193837` |
| | | | | moto->mac | 9.2 | 23.6 | 63.2 | 72.3 | pass |  |
| B5 | Mac with Moto | as found | pass | mac->moto | 7.7 | 25.0 | 64.8 | 74.1 | pass | `b1-B5-20261202-195052` |
| | | | | moto->mac | 20.1 | 32.9 | 47.3 | 56.5 | pass |  |
| C1 | Pixel with Moto | as found | pass | pixel->moto | 4.9 | 19.4 | 60.6 | 70.4 | pass | `b1-C1-20261202-190551` |
| | | | | moto->pixel | 14.1 | 26.9 | 41.8 | 51.6 | pass |  |
| C2 | Pixel with Moto | as found | pass | pixel->moto | 10.5 | 28.2 | 69.4 | 79.1 | pass | `b1-C2-20261202-191807` |
| | | | | moto->pixel | 22.8 | 35.6 | 50.5 | 60.4 | pass |  |
| C3 | Pixel with Moto | as found | FAIL | pixel->moto | 35.2 | 48.2 | 63.3 | 73.1 | pass | `b1-C3-20261202-193021` |
| | | | | moto->pixel | 22.5 | 40.5 | 81.9 | 91.6 | late |  |
| C4 | Pixel with Moto | as found | pass | pixel->moto | 17.9 | 30.8 | 46.0 | 55.7 | pass | `b1-C4-20261202-194241` |
| | | | | moto->pixel | 5.5 | 23.2 | 64.6 | 74.2 | pass |  |
| C5 | Pixel with Moto | as found | pass | pixel->moto | 24.4 | 37.4 | 52.5 | 62.2 | pass | `b1-C5-20261202-195456` |
| | | | | moto->pixel | 11.8 | 29.6 | 71.0 | 80.7 | pass |  |
| D1 | Mac with Pixel | lower | FAIL | mac->pixel | 5.5 | - | - | - | protocol (peer heard, no connection) | `b1-D1-20261202-200058` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| D2 | Mac with Pixel | lower | FAIL | mac->pixel | 11.7 | - | - | - | protocol (peer heard, no connection) | `b1-D2-20261202-201314` |
| | | | | pixel->mac | - | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| D3 | Mac with Pixel | lower | FAIL | mac->pixel | 5.4 | - | - | - | protocol (peer heard, no connection) | `b1-D3-20261202-202535` |
| | | | | pixel->mac | - | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| D4 | Mac with Pixel | lower | pass | mac->pixel | 5.7 | 19.5 | 59.7 | 68.9 | pass | `b1-D4-20261202-203751` |
| | | | | pixel->mac | 14.8 | 27.7 | 42.2 | 51.4 | pass |  |
| D5 | Mac with Pixel | lower | FAIL | mac->pixel | 93.1 | 108.8 | 148.9 | - | protocol (delivered, no receipt at sender) | `b1-D5-20261202-205007` |
| | | | | pixel->mac | 104.0 | 117.1 | 131.5 | 140.6 | late |  |
| E1 | Mac with Moto | lower | pass | mac->moto | 18.1 | 30.6 | 44.8 | 54.1 | pass | `b1-E1-20261202-200501` |
| | | | | moto->mac | 5.5 | 23.2 | 62.9 | 72.1 | pass |  |
| E2 | Mac with Moto | lower | pass | mac->moto | 23.0 | 35.6 | 49.7 | 59.0 | pass | `b1-E2-20261202-201719` |
| | | | | moto->mac | 11.7 | 28.2 | 67.8 | 77.1 | pass |  |
| E3 | Mac with Moto | lower | FAIL | mac->moto | 31.3 | 47.5 | 87.4 | 96.6 | late | `b1-E3-20261202-202938` |
| | | | | moto->mac | 42.6 | 55.4 | 69.9 | 79.1 | pass |  |
| E4 | Mac with Moto | lower | pass | mac->moto | 33.7 | 46.2 | 60.3 | 69.6 | pass | `b1-E4-20261202-204153` |
| | | | | moto->mac | 24.9 | 38.9 | 78.4 | 87.7 | pass |  |
| E5 | Mac with Moto | lower | pass | mac->moto | 10.0 | 26.4 | 66.3 | 75.6 | pass | `b1-E5-20261202-205410` |
| | | | | moto->mac | 21.6 | 34.4 | 48.7 | 58.0 | pass |  |
| F1 | Pixel with Moto | lower | pass | pixel->moto | 17.4 | 30.3 | 45.5 | 55.2 | pass | `b1-F1-20261202-200904` |
| | | | | moto->pixel | 5.7 | 22.6 | 64.0 | 73.7 | pass |  |
| F2 | Pixel with Moto | lower | FAIL | pixel->moto | 23.0 | 39.7 | 81.1 | 90.8 | late | `b1-F2-20261202-202124` |
| | | | | moto->pixel | 34.3 | 47.3 | 62.2 | 72.1 | pass |  |
| F3 | Pixel with Moto | lower | pass | pixel->moto | 6.8 | 24.5 | 65.7 | 75.4 | pass | `b1-F3-20261202-203342` |
| | | | | moto->pixel | 19.1 | 31.9 | 46.8 | 56.7 | pass |  |
| F4 | Pixel with Moto | lower | pass | pixel->moto | 16.8 | 29.7 | 44.8 | 54.6 | pass | `b1-F4-20261202-204557` |
| | | | | moto->pixel | 6.9 | 22.0 | 63.4 | 73.1 | pass |  |
| F5 | Pixel with Moto | lower | pass | pixel->moto | 16.3 | 29.3 | 44.4 | 54.2 | pass | `b1-F5-20261202-205815` |
| | | | | moto->pixel | 5.9 | 21.6 | 63.0 | 72.7 | pass |  |

### Block 2, from 00:02 PST on 2026-12-03: stopped after three scored attempts

The second block was meant to repeat all 30. Its runner was killed at 00:31 (its log ends in
`Killed: 9`, and 00:31 is when that log was last written; what killed it is not recorded). Three
attempts had been scored, all at the volume as found, and **all three passed**. A fourth, A2, was
cut off before it could be scored, and the other 26 never started. These are too few
to pool with block 1 or to say anything about drift between blocks.

| Attempt | Pair | Result | Receipts (s) | Mac load at start | Archive |
|---|---|---|---|---:|---|
| A1 | Mac with Pixel | pass | 71.6, 54.0 | 424 | `b2-A1-*` |
| B1 | Mac with Moto | pass | 71.5, 54.0 | 568 | `b2-B1-*` |
| C1 | Pixel with Moto | pass | 54.7, 73.2 | 869 | `b2-C1-*` |

### Would a longer guard rescue the Pixel-to-Mac direction?

Asked after block 1 (the coordinator's suggestion: repeat cell D with the Pixel sending desk profile
13 or 14). The Pixel already sends profile 14 by default: of the five desk profiles it has the
longest guard (8,192 samples, 170.7 ms, shared with 13 and 15) and the lowest-order modulation
(QPSK). Profile 13 has the same guard over the full 300 Hz to 23 kHz band, and at full volume in
matrix round 1 it recovered 0 of 32 blocks from the Pixel at the Mac, where profile 14 recovered 11
of 11. So no registered profile offers this direction a longer guard than it already had, and the
repeat was not run. The evidence above points elsewhere: the noise at the Mac's microphone (below, under
other work on the same Mac) and the level the Pixel puts out at 13 of 25.

### Recordings of the low-volume Mac-with-Pixel failures

For anyone testing receive-side processing offline (channel shortening, for example): the five
attempts of cell D are in `~/dev/cyrinx-artifacts/garage/coldstart-20261202/`, as
`b1-D1-20261202-200058`, `b1-D2-20261202-201314`, `b1-D3-20261202-202535`,
`b1-D4-20261202-203751` (the pass) and `b1-D5-20261202-205007`. In each, `mac-mic.npy` is the Mac's
continuous recording (float32, 48 kHz, mono) holding the Pixel's undecoded profile-14 frames,
`pixel-mic.pcm` the Pixel's two microphones (16-bit, 48 kHz, interleaved), `attempt.json` the
start times on the host clock, and `timeline.txt` both ends' events from time zero.
`scratch/garage/cold_start_offline.py <directory>` lists every frame in a recording with its
decode result. The empty `b1-D*-195905` to `-195946` directories are the stopped tries, not
attempts.

### Changes after the method was fixed, and runs that do not count

- 18:57, before A1: the script set phone volume with `media volume`, which does not exist on either
  phone; changed to `cmd media_session volume`.
- 19:59: the first try of the lower-volume half (D1 to F5) stopped each attempt within four seconds,
  before anything was played, because `cmd media_session volume --set` is accepted and ignored on
  the Pixel and the script refuses to run when the volume it reads back differs. Changed to
  `cmd audio set-volume`, which took effect on both phones, and the 15 attempts were run from
  20:00. The empty directories of the stopped tries (`b1-D1-20261202-195905` and the 14 after it)
  are kept.

### An uncontrolled variable: other work on the same Mac

During block 1 other agents were running heavy builds and sanitizer suites on this Mac, and they
are expected to during block 2. At 21:07, just after block 1, the one-minute load average was
248. Block 1 has **no record of the load during each attempt**; from block 2 on, every attempt
logs the load average at its start and end (`load_start`, `load_end` in `attempt.json`).

What block 1 does record is each end's own audio counters. Nothing in them lines up with the
failures:

- The Mac's capture reported no overflow and no timestamp gap in any attempt, and its receiver
  ring never overflowed. The passive recorder beside it reported no status flag.
- The Mac's transmitter reported 1,024 to 4,096 underrun samples in **every** Mac attempt, pass
  or fail, with no difference between them (passes 1,024 to 4,096, failures 1,536 to 3,072). Where
  in the output they fall is not established; the Mac's own frames decoded whole from its own
  microphone in A1 (42 of 42 blocks in every one, offline), so at least there they did not fall
  inside a frame.
- Each phone reported no receiver overflow and no capture error. The Moto's transmitter reported
  1,920 underrun samples in E3 (late), E4 (pass) and F5 (pass), and none elsewhere.

So the load cannot be ruled out as a cause of any result, but no failure coincides with an audio
fault either end reported.

**No block 1 attempt can be cleared of this.** Load was measured only once near block 1 (248 at
21:07); later readings were 331 to 736 during the MFSK cells (21:52 to 23:13), 323 to 436 during
the first compact-frame session, and about 950 at 00:12, with memory nearly exhausted for a time
(the coordinator's report). Of block 1's late attempts, C3, E3 and F2, none shows a capture gap,
overflow or capture error at either end, and the Mac's passive recorder reported no discontinuity
in any of them; E3 has the Moto's 1,920 underrun samples, as do E4 and F5, which passed. So
nothing either end reports ties a late attempt to the load, but nothing clears it either. A late
attempt on this Mac tonight is a statement about this bench under this load, not about the modem.

**A load gate was written at 00:13 but no scored attempt ran through it.** The changed script waits
until the Mac's one-minute load average is at most 24, checking every 30 s for up to 20 minutes, and
marks an attempt that had to run anyway. Block 2 was already running, and its three scored attempts
started without waiting: their idle minutes began 4.7, 4.6 and 7.5 s after the attempts did, less
than one 30 s check, at loads of 424, 568 and 869. By the same limit all 20 MFSK attempts (G to
J) and the whole `ca-found` compact-frame session also ran under load. They are kept, but nothing
here was repeated on a quiet Mac. *(Corrected 2026-12-24: an earlier version said the gate applied
from block 2's third attempt. That attempt's record shows it did not.)*

**Room tone per attempt.** Each attempt's recordings include its idle minute, so the noise each
microphone heard just before the link started can be measured
(`scratch/garage/cold_start_roomtone.py`). The Mac's in-band noise (300 Hz to 17 kHz) varied over
about 22 dB across the block, from -48.6 to -70.5 dBFS. **D4, the only lower-volume Mac-with-Pixel
attempt that passed, had the quietest Mac of that cell by about 14 dB** (-70.5 dBFS against -52.6
to -56.2 in D1, D2, D3 and D5). With five attempts that is a coincidence worth testing, not a
demonstrated cause; it is consistent with the Pixel's frames failing at the Mac's demodulator on
signal-to-noise, and with the Mac's own noise varying with something outside this experiment.

| Attempt | Result | Mac idle dBFS (whole, 300-17k) | Phone idle dBFS (whole, 300-17k) | Load at start |
|---|---|---|---|---|
| A1 | pass | -34.8, -50.6 | pixel -79.1, -83.5 | not logged |
| A2 | pass | -37.5, -55.5 | pixel -82.0, -87.5 | not logged |
| A3 | pass | -44.8, -63.2 | pixel -82.5, -85.6 | not logged |
| A4 | pass | -36.6, -49.3 | pixel -80.2, -82.5 | not logged |
| A5 | pass | -40.9, -58.4 | pixel -83.0, -89.6 | not logged |
| B1 | pass | -35.5, -51.2 | moto -67.0, -67.6 | not logged |
| B2 | pass | -35.3, -48.7 | moto -64.3, -65.0 | not logged |
| B3 | pass | -37.9, -54.8 | moto -70.3, -71.2 | not logged |
| B4 | pass | -38.2, -53.8 | moto -69.4, -70.3 | not logged |
| B5 | pass | -38.1, -58.0 | moto -72.5, -74.3 | not logged |
| C1 | pass | -36.8, -54.2 | pixel -80.9, -84.3; moto -69.8, -70.7 | not logged |
| C2 | pass | -40.5, -60.6 | pixel -81.5, -85.0; moto -73.5, -75.7 | not logged |
| C3 | FAIL | -35.6, -48.6 | pixel -80.3, -81.9; moto -64.7, -64.9 | not logged |
| C4 | pass | -43.0, -61.4 | pixel -66.8, -66.9; moto -71.6, -73.2 | not logged |
| C5 | pass | -38.1, -54.2 | pixel -82.1, -86.4; moto -70.0, -70.9 | not logged |
| D1 | FAIL | -37.1, -52.6 | pixel -76.5, -83.6 | not logged |
| D2 | FAIL | -38.2, -54.0 | pixel -80.7, -84.2 | not logged |
| D3 | FAIL | -37.9, -56.2 | pixel -80.9, -88.3 | not logged |
| D4 | pass | -59.5, -70.5 | pixel -84.4, -92.7 | not logged |
| D5 | FAIL | -38.0, -54.9 | pixel -81.7, -87.3 | not logged |
| E1 | pass | -38.0, -54.9 | moto -70.4, -71.5 | not logged |
| E2 | pass | -38.8, -58.0 | moto -72.8, -74.7 | not logged |
| E3 | FAIL | -41.6, -61.3 | moto -74.5, -77.7 | not logged |
| E4 | pass | -39.4, -59.6 | moto -73.5, -76.3 | not logged |
| E5 | pass | -55.0, -68.4 | moto -75.6, -81.4 | not logged |
| F1 | pass | -38.1, -54.1 | pixel -80.7, -84.4; moto -69.7, -70.5 | not logged |
| F2 | FAIL | -38.8, -57.5 | pixel -83.0, -88.7; moto -72.5, -74.1 | not logged |
| F3 | pass | -37.8, -54.3 | pixel -82.4, -86.7; moto -70.0, -70.9 | not logged |
| F4 | pass | -37.4, -52.4 | pixel -81.2, -85.1; moto -68.0, -68.7 | not logged |
| F5 | pass | -37.1, -51.6 | pixel -81.0, -84.4; moto -67.5, -68.0 | not logged |

### Where the seconds went

`scratch/garage/cold_start_airtime.py` finds every frame each end played in that end's own
continuous recording and places it on the attempt's clock, then splits the attempt at the events:
the first `peer-found` at either end, both ends' connections active, and each sender's receipt.
On the frame bearer every frame is one profile frame of about 4 s (profile 12: 3.97 s, profile 14:
4.22 s), whether it carries a beacon, an association message, the short text or a receipt.
The count of frames per end equals the count of transmissions the end itself reported in 25 of
the 30 attempts and is one short in the other five (C3, D5, E3, E4 and F2, all longer runs); which
frame was missed was not established.

**A completed exchange cost 13 frames, close to every time:** about one frame before either end
heard the other, three during association, five for the first message and its receipt, and four
for the second message and its receipt. Measured from the moment either end first heard the other,
the second receipt came 62.7 to 69.1 s later in the 26 attempts that got that far.
So the 90-second deadline is met only when discovery takes under roughly 25 s, and discovery is set
by the beacon schedule (a beacon every 10 s plus up to 10 s of random jitter, each beacon a
4-second frame). Every late attempt (C3, E3, F2) had discovery at 22.5 to 31.3 s, after two
frames had been played without being heard; E4 passed with discovery at 24.9 s and a second
receipt at 87.7 s. Of the 13 frames, the two short texts ride in two; the other eleven are
beacons, association messages and receipts, each a whole 4-second frame. That is where shorter
control messages would save time; how much depends on what replaces them, which this session did
not measure.

| Attempt | Result | Peer first heard (s) | Frames before | Both connected (s) | Frames in association | First receipt (s) | Frames for it | Second receipt (s) | Frames for it | Frames by each end, whole run |
|---|---|---:|---|---:|---|---:|---|---:|---|---|
| A1 | pass | 7.4 | 1 mac + 0 pixel | 29.2 | 1 mac + 2 pixel | 52.9 | 2 mac + 3 pixel | 70.5 | 3 mac + 1 pixel | mac 9 (reported 9), pixel 9 (reported 9) |
| A2 | pass | 6.3 | 0 mac + 1 pixel | 28.4 | 2 mac + 1 pixel | 51.7 | 3 mac + 2 pixel | 69.9 | 1 mac + 3 pixel | mac 9 (reported 9), pixel 9 (reported 9) |
| A3 | pass | 9.9 | 0 mac + 1 pixel | 31.4 | 2 mac + 1 pixel | 54.7 | 3 mac + 2 pixel | 72.9 | 1 mac + 3 pixel | mac 9 (reported 9), pixel 9 (reported 9) |
| A4 | pass | 10.8 | 0 mac + 1 pixel | 31.9 | 2 mac + 1 pixel | 55.3 | 3 mac + 2 pixel | 73.5 | 1 mac + 3 pixel | mac 9 (reported 9), pixel 10 (reported 10) |
| A5 | pass | 7.1 | 0 mac + 1 pixel | 29.4 | 2 mac + 1 pixel | 52.8 | 3 mac + 2 pixel | 71.0 | 1 mac + 3 pixel | mac 9 (reported 9), pixel 9 (reported 9) |
| B1 | pass | 5.8 | 0 mac + 1 moto | 27.6 | 2 mac + 1 moto | 51.0 | 3 mac + 2 moto | 69.1 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| B2 | pass | 8.6 | 0 mac + 1 moto | 31.5 | 2 mac + 1 moto | 54.9 | 3 mac + 2 moto | 73.0 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| B3 | pass | 7.6 | 0 mac + 1 moto | 32.3 | 2 mac + 1 moto | 55.8 | 3 mac + 2 moto | 73.7 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| B4 | pass | 9.2 | 0 mac + 1 moto | 30.9 | 2 mac + 1 moto | 54.5 | 3 mac + 2 moto | 72.3 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| B5 | pass | 7.7 | 1 mac + 0 moto | 32.9 | 1 mac + 2 moto | 56.5 | 2 mac + 3 moto | 74.1 | 3 mac + 1 moto | mac 9 (reported 9), moto 9 (reported 9) |
| C1 | pass | 4.9 | 1 pixel + 0 moto | 26.9 | 1 pixel + 2 moto | 51.6 | 2 pixel + 3 moto | 70.4 | 3 pixel + 1 moto | pixel 9 (reported 9), moto 8 (reported 8) |
| C2 | pass | 10.5 | 1 pixel + 0 moto | 35.6 | 1 pixel + 2 moto | 60.4 | 2 pixel + 3 moto | 79.1 | 3 pixel + 1 moto | pixel 9 (reported 9), moto 8 (reported 8) |
| C3 | FAIL | 22.5 | 1 pixel + 1 moto | 48.2 | 2 pixel + 1 moto | 73.1 | 3 pixel + 2 moto | 91.6 | 1 pixel + 3 moto | pixel 9 (reported 9), moto 9 (reported 10) |
| C4 | pass | 5.5 | 0 pixel + 1 moto | 30.9 | 2 pixel + 1 moto | 55.7 | 3 pixel + 2 moto | 74.2 | 1 pixel + 3 moto | pixel 8 (reported 8), moto 9 (reported 9) |
| C5 | pass | 11.8 | 0 pixel + 1 moto | 37.4 | 2 pixel + 1 moto | 62.2 | 3 pixel + 2 moto | 80.7 | 1 pixel + 3 moto | pixel 8 (reported 8), moto 9 (reported 9) |
| D1 | FAIL | 5.5 | 1 mac + 0 pixel | - | - | - | - | - | - | mac 9 (reported 9), pixel 4 (reported 4) |
| D2 | FAIL | 11.7 | 1 mac + 1 pixel | - | - | - | - | - | - | mac 8 (reported 8), pixel 4 (reported 4) |
| D3 | FAIL | 5.4 | 1 mac + 0 pixel | - | - | - | - | - | - | mac 9 (reported 9), pixel 4 (reported 4) |
| D4 | pass | 5.7 | 1 mac + 0 pixel | 27.7 | 1 mac + 2 pixel | 51.4 | 2 mac + 3 pixel | 68.9 | 3 mac + 1 pixel | mac 7 (reported 7), pixel 7 (reported 7) |
| D5 | FAIL | 93.1 | 4 mac + 5 pixel | 117.1 | 1 mac + 2 pixel | 140.6 | 2 mac + 3 pixel | - | - | mac 10 (reported 11), pixel 10 (reported 10) |
| E1 | pass | 5.5 | 0 mac + 1 moto | 30.6 | 2 mac + 1 moto | 54.1 | 3 mac + 2 moto | 72.1 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| E2 | pass | 11.7 | 0 mac + 1 moto | 35.6 | 2 mac + 1 moto | 59.0 | 3 mac + 2 moto | 77.1 | 1 mac + 3 moto | mac 9 (reported 9), moto 9 (reported 9) |
| E3 | FAIL | 31.3 | 2 mac + 0 moto | 55.4 | 1 mac + 2 moto | 79.1 | 2 mac + 3 moto | 96.6 | 3 mac + 1 moto | mac 10 (reported 10), moto 9 (reported 10) |
| E4 | pass | 24.9 | 1 mac + 1 moto | 46.2 | 2 mac + 1 moto | 69.6 | 3 mac + 2 moto | 87.7 | 1 mac + 3 moto | mac 10 (reported 10), moto 9 (reported 10) |
| E5 | pass | 9.9 | 1 mac + 0 moto | 34.4 | 1 mac + 2 moto | 58.0 | 2 mac + 3 moto | 75.6 | 3 mac + 1 moto | mac 9 (reported 9), moto 9 (reported 9) |
| F1 | pass | 5.7 | 0 pixel + 1 moto | 30.3 | 2 pixel + 1 moto | 55.2 | 3 pixel + 2 moto | 73.7 | 1 pixel + 3 moto | pixel 8 (reported 8), moto 9 (reported 9) |
| F2 | FAIL | 23.0 | 2 pixel + 0 moto | 47.3 | 1 pixel + 2 moto | 72.1 | 2 pixel + 3 moto | 90.8 | 3 pixel + 1 moto | pixel 10 (reported 10), moto 8 (reported 9) |
| F3 | pass | 6.8 | 1 pixel + 0 moto | 31.9 | 1 pixel + 2 moto | 56.7 | 2 pixel + 3 moto | 75.4 | 3 pixel + 1 moto | pixel 9 (reported 9), moto 8 (reported 8) |
| F4 | pass | 6.9 | 0 pixel + 1 moto | 29.7 | 2 pixel + 1 moto | 54.6 | 3 pixel + 2 moto | 73.1 | 1 pixel + 3 moto | pixel 8 (reported 8), moto 9 (reported 9) |
| F5 | pass | 5.9 | 0 pixel + 1 moto | 29.3 | 2 pixel + 1 moto | 54.2 | 3 pixel + 2 moto | 72.7 | 1 pixel + 3 moto | pixel 8 (reported 8), moto 9 (reported 9) |

## The MFSK control bearer from cold (item 4)

### Method, fixed at 21:52 PST before its first scored attempt

The same attempt script and scoring as the scoreboard (60 s idle, 90 s deadline, 150 s run, 45 s
linger, volume as found), with the link's control messages on the MFSK control bearer
(`--bearer mfsk`) instead of whole profile frames; the short texts still travel as profile frames
(Mac 12, phone 14). Block 1's cells A and B are the frame-bearer comparison. The Mac runs
`cyrinx-air-link` built in release from PR #247's head (2121034, which adds `--geometry`; the C
library is unchanged from `main`), SHA-256
`6346956694d201726577faa6a6802c9cb1973caf08d101eb62e4daee5d2a4cdf`; the phones run the same APK as
block 1, whose `link` command already takes a geometry.

| Cell | Pair | Control geometry | Attempts |
|---|---|---|---:|
| G | Mac with Pixel | 240 ms symbols (S240_K165, the link's default) | 5 |
| H | Mac with Moto | 240 ms | 5 |
| I | Mac with Pixel | 120 ms symbols (S120_K45) | 5 |
| J | Mac with Moto | 120 ms | 5 |

Order G1, H1, I1, J1, G2, and so on. The 360 ms geometry cannot run: the link refuses its own
default configuration at that geometry (issue #246, found in a dry run while adding the option).

One unscored shakedown at 240 ms with 10 s idle (`shakedown-mfsk240-mac-pixel-20261202-214829`):
both ends found each other (6.4 and 14.8 s), no connection formed in 150 s, and the Mac
transmitted 3 times in all.

### Result, 21:52 to 23:13 PST: 0 of 20

| Cell | Pair | Geometry | Passed by 90 s | Phone heard the Mac | Mac heard the phone | Connection active at either end |
|---|---|---|---:|---:|---:|---:|
| G | Mac with Pixel | 240 ms | 0 of 5 | 5 of 5 | 2 of 5 | 2 of 5 (no message delivered) |
| H | Mac with Moto | 240 ms | 0 of 5 | 5 of 5 | 4 of 5 | 1 of 5 (Mac to Moto delivered, receipt at 97.4 s; Moto to Mac lost) |
| I | Mac with Pixel | 120 ms | 0 of 5 | 3 of 5 | 0 of 5 | 0 of 5 |
| J | Mac with Moto | 120 ms | 0 of 5 | 5 of 5 | 1 of 5 | 0 of 5 |

No attempt passed. The phones heard the Mac's MFSK beacons in 18 of 20 attempts; the Mac heard
a phone's in 7 of 20. That is the direction the earlier simulated comparison said the MFSK floor
would fail (phone to Mac, `docs/CONTROL_BEARER.md`), and the same direction block 1 found weakest
on the frame bearer. The same pairs on the frame bearer passed 10 of 10 two hours earlier (cells A
and B).

Conditions differed from block 1 in one known way: the Mac's load average was 331 to 736 during
these attempts (logged per attempt), against 248 measured once just after block 1. The Mac's
in-band room tone, -51.1 to -61.0 dBFS over the idle minutes, was within block 1's range, and no
end reported a capture overflow, receiver overflow or capture error (the Mac reported transmitter
underruns, as in every block 1 attempt). The failure stage labels in the table below come from the
frame-bearer rule, whose frame counters do not count MFSK control messages; for these cells the
heard and connected columns above are the evidence.

| Attempt | Pair | Volume | Result | Direction | Found peer (s) | Connected (s) | Message in (s) | Receipt (s) | Stage | Archive |
|---|---|---|---|---|---:|---:|---:|---:|---|---|
| G1 | Mac with Pixel, MFSK 240 ms | as found | FAIL | mac->pixel | 7.9 | - | - | - | protocol (peer heard, no connection) | `m-G1-20261202-215211` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| G2 | Mac with Pixel, MFSK 240 ms | as found | FAIL | mac->pixel | -0.0 | 38.2 | - | - | protocol (connected, message not delivered) | `m-G2-20261202-220817` |
| | | | | pixel->mac | 35.9 | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| G3 | Mac with Pixel, MFSK 240 ms | as found | FAIL | mac->pixel | 23.6 | 36.4 | - | - | protocol (connected, message not delivered) | `m-G3-20261202-222419` |
| | | | | pixel->mac | 33.4 | 46.2 | - | - | demodulation (damaged blocks, message incomplete) |  |
| G4 | Mac with Pixel, MFSK 240 ms | as found | FAIL | mac->pixel | 9.9 | - | - | - | protocol (peer heard, no connection) | `m-G4-20261202-224023` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| G5 | Mac with Pixel, MFSK 240 ms | as found | FAIL | mac->pixel | 19.4 | - | - | - | protocol (peer heard, no connection) | `m-G5-20261202-225626` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| H1 | Mac with Moto, MFSK 240 ms | as found | FAIL | mac->moto | 14.9 | 27.3 | 39.4 | 97.4 | late | `m-H1-20261202-215612` |
| | | | | moto->mac | 5.0 | 17.9 | - | - | demodulation (damaged blocks, message incomplete) |  |
| H2 | Mac with Moto, MFSK 240 ms | as found | FAIL | mac->moto | 20.0 | - | - | - | protocol (peer heard, no connection) | `m-H2-20261202-221218` |
| | | | | moto->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| H3 | Mac with Moto, MFSK 240 ms | as found | FAIL | mac->moto | 17.4 | - | - | - | protocol (peer heard, no connection) | `m-H3-20261202-222820` |
| | | | | moto->mac | 4.8 | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| H4 | Mac with Moto, MFSK 240 ms | as found | FAIL | mac->moto | 14.7 | - | - | - | protocol (peer heard, no connection) | `m-H4-20261202-224423` |
| | | | | moto->mac | 4.8 | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| H5 | Mac with Moto, MFSK 240 ms | as found | FAIL | mac->moto | 17.7 | - | - | - | protocol (peer heard, no connection) | `m-H5-20261202-230026` |
| | | | | moto->mac | 6.0 | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| I1 | Mac with Pixel, MFSK 120 ms | as found | FAIL | mac->pixel | - | - | - | - | acquisition/demodulation (no peer frame decoded) | `m-I1-20261202-220014` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| I2 | Mac with Pixel, MFSK 120 ms | as found | FAIL | mac->pixel | 55.2 | - | - | - | protocol (peer heard, no connection) | `m-I2-20261202-221618` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| I3 | Mac with Pixel, MFSK 120 ms | as found | FAIL | mac->pixel | 2.8 | - | - | - | protocol (peer heard, no connection) | `m-I3-20261202-223221` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| I4 | Mac with Pixel, MFSK 120 ms | as found | FAIL | mac->pixel | - | - | - | - | acquisition/demodulation (no peer frame decoded) | `m-I4-20261202-224824` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| I5 | Mac with Pixel, MFSK 120 ms | as found | FAIL | mac->pixel | 6.6 | - | - | - | protocol (peer heard, no connection) | `m-I5-20261202-230427` |
| | | | | pixel->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| J1 | Mac with Moto, MFSK 120 ms | as found | FAIL | mac->moto | 14.5 | - | - | - | protocol (peer heard, no connection) | `m-J1-20261202-220416` |
| | | | | moto->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| J2 | Mac with Moto, MFSK 120 ms | as found | FAIL | mac->moto | 24.4 | - | - | - | protocol (peer heard, no connection) | `m-J2-20261202-222018` |
| | | | | moto->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| J3 | Mac with Moto, MFSK 120 ms | as found | FAIL | mac->moto | 36.7 | - | - | - | protocol (peer heard, no connection) | `m-J3-20261202-223622` |
| | | | | moto->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |
| J4 | Mac with Moto, MFSK 120 ms | as found | FAIL | mac->moto | 21.8 | - | - | - | protocol (peer heard, no connection) | `m-J4-20261202-225225` |
| | | | | moto->mac | 10.6 | - | - | - | demodulation (damaged blocks, message incomplete) |  |
| J5 | Mac with Moto, MFSK 120 ms | as found | FAIL | mac->moto | 16.4 | - | - | - | protocol (peer heard, no connection) | `m-J5-20261202-230828` |
| | | | | moto->mac | - | - | - | - | acquisition/demodulation (no peer frame decoded) |  |

## The compact OFDM control frame over the air

### Why

Block 1's failures were mostly late, not lost, because every control message rides a 4-second
frame. An offline comparison (PR #241, `docs/spikes/c2-compact-control-frame-20261202.md` on its
branch) found in **simulation** that a compact coded OFDM control frame of 0.64 s (16-byte slot)
or 0.81 s (64-byte slot) delivered every trial message and completed every beacon-reply and
grant-receipt exchange in one round, where the C MFSK bearer at 240 and 360 ms, a hopped MFSK
and the 4-second frame bearer did not meet its bar. That simulation passed computed waveforms
through room responses **measured at this same desk**, so this trial is not independent of it in
room, devices or placement: it tests whether the simulation's prediction holds on real air here,
nothing about any other room.

### Method, fixed at 22:22 PST before the first scored play

`scratch/garage/compact_air.py record`, one session per volume, under the bench audio lock.
Changed at 23:14, before any play: `ca-found` runs in the gap before block 2 may start (00:02),
`ca-lower` after block 2 and matrix round 2. The candidate and its receiver are the spike's own code, copied
unchanged from `research/c2-control-frame` at 283a31b8 (`compact_ofdm.py`, `bearer.py`,
`clib_core.py`; each session records their SHA-256); the frame-bearer baseline is the spike's
`bearer.py` over this commit's C batch codec. File playback and recording only; the live link is
not involved.

- **Every device records continuously** throughout the session (Mac microphone; both phone
  microphones through `rec_pcm`; each transmitter also records itself).
- **Each device transmits in turn** (Mac, Pixel, Moto) after a minute in which nothing plays.
  Five repetitions of four messages, a 16-byte beacon, a 16-byte grant, a 13-byte receipt and a
  64-byte acknowledgement, each sent once as a compact frame and once as a frame-bearer frame
  carrying the same fresh random bytes (profile 12 from the Mac, profile 14 from a phone, as in
  the live link). Within a repetition the eight transmissions are in seeded random order, 1 s
  apart: 40 transmissions per transmitter. Compact frames are scaled to the frame-bearer frame's
  digital peak (0.5).
- **First after idle**: the first transmission of each segment is a beacon, compact for the Mac
  and the Moto and frame-bearer for the Pixel in the first session, the other way round in the
  second; it is reported apart and left out of the per-message counts.
- **Sessions**: `ca-found` at the volume as found; `ca-lower` at the scoreboard's lower volume
  (Mac 50 %, Pixel 13 of 25, Moto 8 of 15), restored and read back after.
- **Scoring, blind**: the spike's compact receiver runs over each whole continuous recording
  with no start times; frame-bearer frames are found by their chirp over the whole recording and
  each candidate decoded by the batch codec. A delivery is a decoded message equal to one that
  transmitter sent in that segment as that kind; anything else decoded is a false message.
  **Microphone 0 is the primary score**; each microphone is also scored alone. False detections
  are also counted on each recording's idle minute (the compact receiver's threshold crossings
  and messages).
- **Transactions** as observed sequences under the spike's rule: consecutive trials of the
  request direction and of the reply direction, a round costing both airtimes plus 2 x 0.65 s,
  retried until both arrive in one round, failed once the next round would end after 20 s;
  reported as the number finished within 10 s. Beacon-reply is a beacon each way; grant-ack is a
  16-byte grant out and the 64-byte acknowledgement back. With five trials per message per
  direction, at most five sequences per cell can form, so these counts are indicative, not a
  test of the spike's 143-of-150 bar.

| Cell | Pairs covered | Volume | Transmissions |
|---|---|---|---:|
| ca-found | every ordered pair of Mac, Pixel and Moto | as found | 120 (40 per transmitter, 20 compact and 20 frame-bearer) |
| ca-lower | the same | lower | 120 |

### Session `ca-found`, volume as found, 23:14 to 23:31 PST

Archive `compact-air-20261202/ca-found-20261202-231356` (`record.json` holds every payload and
the spike files' hashes; `tx-<device>.npz` the exact samples played; `seg-<tx>.rx-<device>.*` the
continuous recordings). The Mac's one-minute load average was 323 to 436 at the segments' starts
and ends (`record.json`).

- **The compact frame delivered every message on every path**, on every microphone alone: 116 of
  116 on microphone 0 after the first transmissions (the same on microphone 1), and every first
  transmission after the idle minute. No
  false message in any recording and no compact-receiver detection on any idle minute.
- **The frame bearer, decoded as the spike's baseline does (one microphone), delivered everything
  except Mac to Pixel: 0 of 20 on microphone 0 and 1 of 20 on microphone 1.** With both Pixel
  microphones given to the decoder, as the live link does on a phone (an addition to the spike's
  method, made after this session was recorded and before it was written up), it delivered 20 of
  20. So the one-microphone baseline understates the live link on the Pixel; the matrix showed the
  same for profile 12.
- **Every observed sequence finished in its first round**, wherever its messages arrived: compact
  beacon-reply in 2.6 s and grant-ack in 2.8 s; frame bearer 9.5 s (Mac to phone and back) or 9.7 s
  (phone to phone), just inside the 10 s bar. Only four or five sequences can form per cell from
  five trials, so this shows the round times, not a rate.

| Volume | From | To | Mic | Kind | Beacon 16 | Grant 16 | Receipt 13 | Ack 64 |
|---|---|---|---|---|---:|---:|---:|---:|
| as found | mac | moto | both (frame bearer only) | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | mac | moto | mic0 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | mac | moto | mic0 | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | mac | moto | mic1 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | mac | moto | mic1 | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | mac | pixel | both (frame bearer only) | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | mac | pixel | mic0 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | mac | pixel | mic0 | frame | 0/5 | 0/5 | 0/5 | 0/5 |
| as found | mac | pixel | mic1 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | mac | pixel | mic1 | frame | 0/5 | 0/5 | 0/5 | 1/5 |
| as found | moto | mac | mic0 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | moto | mac | mic0 | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | moto | pixel | both (frame bearer only) | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | moto | pixel | mic0 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | moto | pixel | mic0 | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | moto | pixel | mic1 | compact | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | moto | pixel | mic1 | frame | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | pixel | mac | mic0 | compact | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | pixel | mac | mic0 | frame | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | pixel | moto | both (frame bearer only) | frame | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | pixel | moto | mic0 | compact | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | pixel | moto | mic0 | frame | 4/4 | 5/5 | 5/5 | 5/5 |
| as found | pixel | moto | mic1 | compact | 5/5 | 5/5 | 5/5 | 5/5 |
| as found | pixel | moto | mic1 | frame | 4/4 | 5/5 | 5/5 | 5/5 |

First transmission after the idle minute:

| Volume | From | To | Mic | Kind | Delivered |
|---|---|---|---|---|---|
| as found | mac | pixel | mic0 | compact | yes |
| as found | mac | pixel | mic1 | compact | yes |
| as found | mac | moto | mic0 | compact | yes |
| as found | mac | moto | mic1 | compact | yes |
| as found | pixel | mac | mic0 | frame | yes |
| as found | pixel | moto | mic0 | frame | yes |
| as found | pixel | moto | mic1 | frame | yes |
| as found | pixel | moto | both (frame bearer only) | frame | yes |
| as found | moto | mac | mic0 | compact | yes |
| as found | moto | pixel | mic0 | compact | yes |
| as found | moto | pixel | mic1 | compact | yes |

False messages (decoded bytes matching nothing sent) over each whole recording, and compact-receiver detections and messages on the idle minute:

| Volume | From | To | Mic | False messages, whole recording | Idle: detections | Idle: messages |
|---|---|---|---|---:|---:|---:|
| as found | mac | moto | both (frame bearer only) | 0 | 0 | 0 |
| as found | mac | moto | mic0 | 0 | 0 | 0 |
| as found | mac | moto | mic1 | 0 | 0 | 0 |
| as found | mac | pixel | both (frame bearer only) | 0 | 0 | 0 |
| as found | mac | pixel | mic0 | 0 | 0 | 0 |
| as found | mac | pixel | mic1 | 0 | 0 | 0 |
| as found | moto | mac | mic0 | 0 | 0 | 0 |
| as found | moto | pixel | both (frame bearer only) | 0 | 0 | 0 |
| as found | moto | pixel | mic0 | 0 | 0 | 0 |
| as found | moto | pixel | mic1 | 0 | 0 | 0 |
| as found | pixel | mac | mic0 | 0 | 0 | 0 |
| as found | pixel | moto | both (frame bearer only) | 0 | 0 | 0 |
| as found | pixel | moto | mic0 | 0 | 0 | 0 |
| as found | pixel | moto | mic1 | 0 | 0 | 0 |

Observed sequences on microphone 0 (finished within 10 s of those formed; 20 s give-up):

| Volume | Pair (initiator first) | Transaction | Kind | Within 10 s | Formed | Completion times (s) |
|---|---|---|---|---:|---:|---|
| as found | mac to pixel | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | mac to pixel | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | mac to pixel | beacon-reply | frame | 0 | 2 | fail, fail |
| as found | mac to pixel | grant-ack | frame | 0 | 2 | fail, fail |
| as found | mac to moto | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | mac to moto | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | mac to moto | beacon-reply | frame | 5 | 5 | 9.5, 9.5, 9.5, 9.5, 9.5 |
| as found | mac to moto | grant-ack | frame | 5 | 5 | 9.5, 9.5, 9.5, 9.5, 9.5 |
| as found | pixel to mac | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | pixel to mac | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | pixel to mac | beacon-reply | frame | 0 | 2 | fail, fail |
| as found | pixel to mac | grant-ack | frame | 0 | 2 | fail, fail |
| as found | pixel to moto | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | pixel to moto | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | pixel to moto | beacon-reply | frame | 4 | 4 | 9.7, 9.7, 9.7, 9.7 |
| as found | pixel to moto | grant-ack | frame | 5 | 5 | 9.7, 9.7, 9.7, 9.7, 9.7 |
| as found | moto to mac | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | moto to mac | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | moto to mac | beacon-reply | frame | 5 | 5 | 9.5, 9.5, 9.5, 9.5, 9.5 |
| as found | moto to mac | grant-ack | frame | 5 | 5 | 9.5, 9.5, 9.5, 9.5, 9.5 |
| as found | moto to pixel | beacon-reply | compact | 4 | 4 | 2.6, 2.6, 2.6, 2.6 |
| as found | moto to pixel | grant-ack | compact | 5 | 5 | 2.8, 2.8, 2.8, 2.8, 2.8 |
| as found | moto to pixel | beacon-reply | frame | 4 | 4 | 9.7, 9.7, 9.7, 9.7 |
| as found | moto to pixel | grant-ack | frame | 5 | 5 | 9.7, 9.7, 9.7, 9.7, 9.7 |

## Device-pair matrix

### Method

`scratch/garage/pair_matrix.py record`, one round under the bench audio lock, phones and Mac at
the volume as found. Every device that is not transmitting records throughout; the transmitter
records itself.

1. **Ranging** for each pair: both devices play chirp trains at once while both record
   (`rangefind.py`'s two-way method).
2. For each transmitter in turn (Mac, Pixel, Moto): **a minute of idle**, then **known frames**,
   each with a fresh random payload, the same signal on both output channels: profile 14 first
   (the first frame after the idle minute), then 1, 2, 7, 11, 12, 13, 14 again and 15; then
   **exponential sweeps**, 40 Hz to 22 kHz over 3 s, on output channel 0 alone, channel 1 alone and
   both. A phone plays through the HIL app's `playrec_pcm` in four calls ([14, 1, 2, 7], [11, 12,
   13], [14, 15], sweeps); the Mac plays the same four pieces through Core Audio.
3. `pair_matrix.py score` finds each frame by its chirp preamble, decodes it with this commit's
   batch decoder (`cyrinx_batch_decode_v2` with the profile it was sent with, so with that profile's
   own receiver) on each microphone alone and on both, and counts blocks whose bytes equal the
   bytes sent. Sweeps are deconvolved into impulse responses.

Every transmitted sample is kept beside the recordings (`tx-<device>.npz`, with every payload in
`record.json`). The scorer was checked on synthetic recordings (a delay, one echo, noise) before
use. Its first version placed frames by correlating a whole 12-second piece; in the Pixel's
recording of the Mac it locked onto the wrong piece, and the clock offset between devices smears
such a match. It now places each frame at its own chirp and was rerun on round 1; the numbers
below are from that run.

### Round 1, 21:05 to 21:21 PST (`matrix-20261202/m1-20261202-210531`)

Ranging: Mac to Moto 20.0 cm, Pixel to Moto 38.0 to 41.2 cm (by microphone pair); Mac to Pixel
failed (below, under what could not be run).

Blocks recovered, round `m1-20261202-210531` (verified against the bytes sent; `14*` is the first frame after a minute of idle, `14` the same profile later in the same segment):

| From | To | Microphones | 14* | 1 | 2 | 7 | 11 | 12 | 13 | 14 | 15 |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| mac | pixel | mic0 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 0/42 | 28/32 | 11/11 | 16/23 |
| mac | pixel | mic1 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 3/42 | 23/32 | 11/11 | 13/23 |
| mac | pixel | both | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| mac | moto | mic0 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| mac | moto | mic1 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| mac | moto | both | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| mac | mac (self) | one | 0/11 | 75/75 | 75/75 | 75/75 | 0/21 | 42/42 | 32/32 | 0/11 | 23/23 |
| pixel | mac | one | 11/11 | 0/75 | 0/75 | 0/75 | 0/21 | 0/42 | 0/32 | 11/11 | 19/23 |
| pixel | moto | mic0 | 11/11 | 0/75 | 0/75 | 0/75 | 3/21 | 16/42 | 0/32 | 11/11 | 23/23 |
| pixel | moto | mic1 | 11/11 | 0/75 | 0/75 | 0/75 | 3/21 | 16/42 | 0/32 | 11/11 | 23/23 |
| pixel | moto | both | 11/11 | 0/75 | 0/75 | 0/75 | 3/21 | 16/42 | 0/32 | 11/11 | 23/23 |
| pixel | pixel (self) | mic0 | 11/11 | 2/75 | 0/75 | 9/75 | 21/21 | 41/42 | 32/32 | 11/11 | 23/23 |
| pixel | pixel (self) | mic1 | 11/11 | 0/75 | 0/75 | 5/75 | 21/21 | 39/42 | 32/32 | 11/11 | 23/23 |
| pixel | pixel (self) | both | 11/11 | 33/75 | 46/75 | 49/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| moto | mac | one | 11/11 | 0/75 | 0/75 | 0/75 | 20/21 | 12/42 | 0/32 | 11/11 | 23/23 |
| moto | pixel | mic0 | 11/11 | 0/75 | 0/75 | 0/75 | 17/21 | 5/42 | 19/32 | 11/11 | 23/23 |
| moto | pixel | mic1 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 6/42 | 16/32 | 11/11 | 23/23 |
| moto | pixel | both | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| moto | moto (self) | mic0 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| moto | moto (self) | mic1 | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |
| moto | moto (self) | both | 11/11 | 0/75 | 0/75 | 0/75 | 21/21 | 42/42 | 32/32 | 11/11 | 23/23 |

Room tone during the minute of idle (whole-band RMS, dBFS):

| Recording during | Receiver | Microphone | RMS (dBFS) |
|---|---|---|---:|
| mac idle | pixel | mic0 | -81.5 |
| mac idle | pixel | mic1 | -79.0 |
| mac idle | moto | mic0 | -69.0 |
| mac idle | moto | mic1 | -69.0 |
| pixel idle | mac | mic0 | -43.7 |
| pixel idle | moto | mic0 | -73.4 |
| pixel idle | moto | mic1 | -73.4 |
| moto idle | mac | mic0 | -39.3 |
| moto idle | pixel | mic0 | -83.4 |
| moto idle | pixel | mic1 | -82.0 |

Sweeps (impulse response per output arrangement and receiving microphone):

| From | Output | To | Microphone | Peak over noise (dB) | Energy after 16 ms | Energy after 85.3 ms |
|---|---|---|---|---:|---:|---:|
| mac | both | pixel | mic0 | 73.8 | 0.594 | 0.076 |
| mac | both | pixel | mic1 | 75.0 | 0.524 | 0.071 |
| mac | ch0 | pixel | mic0 | 76.4 | 0.510 | 0.061 |
| mac | ch0 | pixel | mic1 | 71.5 | 0.675 | 0.100 |
| mac | ch1 | pixel | mic0 | 74.9 | 0.421 | 0.054 |
| mac | ch1 | pixel | mic1 | 73.2 | 0.484 | 0.061 |
| mac | both | moto | mic0 | 82.9 | 0.092 | 0.014 |
| mac | both | moto | mic1 | 82.9 | 0.092 | 0.014 |
| mac | ch0 | moto | mic0 | 70.8 | 0.448 | 0.070 |
| mac | ch0 | moto | mic1 | 70.8 | 0.448 | 0.070 |
| mac | ch1 | moto | mic0 | 83.4 | 0.056 | 0.008 |
| mac | ch1 | moto | mic1 | 83.4 | 0.056 | 0.008 |
| mac | both | mac (self) | mic0 | 83.3 | 0.009 | 0.002 |
| mac | ch0 | mac (self) | mic0 | 83.8 | 0.005 | 0.001 |
| mac | ch1 | mac (self) | mic0 | 77.5 | 0.064 | 0.012 |
| pixel | both | mac | mic0 | 50.1 | 0.781 | 0.243 |
| pixel | ch0 | mac | mic0 | 45.4 | 0.838 | 0.260 |
| pixel | ch1 | mac | mic0 | 48.1 | 0.812 | 0.257 |
| pixel | both | moto | mic0 | 63.3 | 0.100 | 0.018 |
| pixel | both | moto | mic1 | 63.3 | 0.100 | 0.018 |
| pixel | ch0 | moto | mic0 | 54.9 | 0.180 | 0.027 |
| pixel | ch0 | moto | mic1 | 54.9 | 0.180 | 0.027 |
| pixel | ch1 | moto | mic0 | 63.2 | 0.089 | 0.020 |
| pixel | ch1 | moto | mic1 | 63.2 | 0.089 | 0.020 |
| pixel | both | pixel (self) | mic0 | 64.3 | 0.006 | 0.001 |
| pixel | both | pixel (self) | mic1 | 64.6 | 0.001 | 0.000 |
| pixel | ch0 | pixel (self) | mic0 | 61.3 | 0.033 | 0.006 |
| pixel | ch0 | pixel (self) | mic1 | 63.8 | 0.001 | 0.000 |
| pixel | ch1 | pixel (self) | mic0 | 64.6 | 0.004 | 0.001 |
| pixel | ch1 | pixel (self) | mic1 | 62.3 | 0.021 | 0.004 |
| moto | both | mac | mic0 | 62.4 | 0.141 | 0.046 |
| moto | ch0 | mac | mic0 | 63.6 | 0.076 | 0.020 |
| moto | ch1 | mac | mic0 | 56.1 | 0.486 | 0.169 |
| moto | both | pixel | mic0 | 57.8 | 0.116 | 0.033 |
| moto | both | pixel | mic1 | 54.5 | 0.122 | 0.025 |
| moto | ch0 | pixel | mic0 | 12.2 | 0.970 | 0.829 |
| moto | ch0 | pixel | mic1 | 13.4 | 0.968 | 0.836 |
| moto | ch1 | pixel | mic0 | 55.8 | 0.565 | 0.168 |
| moto | ch1 | pixel | mic1 | 54.1 | 0.543 | 0.181 |
| moto | both | moto (self) | mic0 | 58.0 | 0.006 | 0.002 |
| moto | both | moto (self) | mic1 | 58.0 | 0.006 | 0.002 |
| moto | ch0 | moto (self) | mic0 | 56.1 | 0.193 | 0.048 |
| moto | ch0 | moto (self) | mic1 | 56.1 | 0.193 | 0.048 |
| moto | ch1 | moto (self) | mic0 | 57.6 | 0.004 | 0.001 |
| moto | ch1 | moto (self) | mic1 | 57.6 | 0.004 | 0.001 |

What the table shows, on this desk, in this round:

- **Released profiles 1, 2 and 7 recovered no block on any path between two devices.** Profile 1,
  with its 16 ms guard, had never been sent at this desk; it fails here too, including at 20 cm
  from the Mac. The Mac's own microphone decodes all three from its own speakers (75 of 75 each),
  so the Mac's frames left its speakers decodable; the Pixel's own microphones recover 33 to 49 of
  75 of its own with both combined, and the Moto's own recording none.
- **Desk profile 14 recovered every block on every path**, and profile 15 on every path but
  Pixel to Mac (19 of 23). The wide-band desk profiles 11 to 13 crossed every path from the Mac, but **from either phone
  to the Mac recovered 0 to 20 of their blocks** (from the Pixel, none at all), and from the Pixel
  to the Moto 0 to 16.
- **Two microphones matter on the Pixel.** Mac to Pixel, profile 12: 0 and 3 of 42 blocks on each
  microphone alone, 42 of 42 combined; Moto to Pixel the same pattern (5, 6, 42). The Moto delivers
  the same signal on both channels in every recording here (identical results and sweep figures),
  so it has effectively one microphone in this capture mode.
- **No first-frame penalty was seen.** The frame after a minute of idle (`14*`) recovered exactly
  what the same profile did later, on every path, including from the Moto. This tests a phone
  opening a new playback after idle, which is how `playrec_pcm` plays; the live link instead plays
  digital silence continuously between frames. The reviewer's report concerned the Moto; it is
  not reproduced in this form.
- **The Mac's own recordings lose the first frame of each piece** (14, 11 and the second 14: the
  three pieces' first frames), while the Moto and the Pixel decoded those same frames in full. The
  loss is at the Mac's input as a capture opens, not in what it played; it does not affect the
  continuous recordings of the cold-start attempts.
- **The Mac's microphone is far noisier than either phone's.** Over the idle minute it read -39 to
  -44 dBFS whole-band, against -69 to -73 at the Moto and -79 to -83 at the Pixel. Most of it is
  below 300 Hz (next section). Its source was not identified; fan noise from the other work on this
  Mac is a candidate, not a finding.
- **Echo beyond the long guards is small on most paths but not all.** With both Mac speakers
  playing, 1.4 % of the impulse response's energy arrives more than 85.3 ms after the direct sound
  at the Moto and 7.1 to 7.6 % at the Pixel (up to 10 % with one speaker). From the Pixel to
  the Mac it is 24 to 26 %, and more than 78 % of the energy arrives later than 16 ms after the
  direct sound, with a peak only 45 to 50 dB over the noise; that is the path on which the
  wide-band profiles recovered nothing. One output channel can behave very differently from the
  other: the Moto's channel 0 alone reached the Pixel 12 to 13 dB over noise against 54 to 56 dB
  for channel 1, and the Mac's channel 0 alone reached the Moto with 45 % of the energy after
  16 ms against 6 % for channel 1. Which physical speaker each channel drives was not established.


## What could not be run, and why

- **The rest of the plan.** Of block 2's 30 attempts, three finished, one was cut off before it could
  be scored and 26 never started, because the program running them was killed (above). The planned
  second round of device measurements (the matrix) and the lower-volume test of the short control
  bursts (`ca-lower`) did not run either; no log says why.

- **iPhones.** `xcrun devicectl list devices` shows D15P (iPhone 15 Pro Max, last connected
  2026-11-13) and D17P (iPhone 17 Pro Max, last connected 2026-10-23) as paired but
  `unavailable`. Neither appears on the Mac's USB bus at all (`ioreg -p IOUSB` lists both Android
  phones, hubs, a camera and an audio interface, and no iPhone), so the cause is not a lock screen
  or trust prompt, which would still enumerate: the phones are not connected by a working data
  cable, or are powered off. Blocked until someone at the bench connects them. David has said
  (2026-12-02, in flight) that iPhone is in scope for 3.0, so this is a gap in the evidence for
  3.0, not only in this session. **What a person must do:** connect each iPhone to the Mac with a
  cable that carries data (not a charge-only cable or a port on a charging-only hub), unlock it,
  accept "Trust This Computer" if asked, and confirm that `xcrun devicectl list devices` shows it
  as `available (paired)` with Developer Mode on. Even then there is no iOS streaming adapter, so
  the live link cannot run on an iPhone; what can run is the older batch test app
  (`Apps/HIL/iOS`), which would let an iPhone send and receive the matrix's known frames.
- **Mac-to-Pixel ranging (matrix round 1) is a failed measurement.** The estimator reported 2.37 m
  (both Pixel microphones, spread 1 to 3 mm). It cannot be right: the same run put the Moto 20.0
  cm from the Mac and the Pixel 38 to 41 cm from the Moto, so by the triangle inequality the Pixel
  is at most about 61 cm from the Mac. With the estimator's first-arrival threshold lowered from
  half the strongest peak to 0.3 of it, the same recordings give 0.58 and 0.60 m, near the 63 cm of
  2026-11-30: the direct sound on that path is weaker than half of a reflection arriving about
  5 ms later. Issue #240, archive `matrix-20261202/m1-20261202-210531/ranging-mac-pixel.*`. No
  Mac-to-Pixel distance from tonight is used anywhere in this document.

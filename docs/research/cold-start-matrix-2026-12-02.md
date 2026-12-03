# Cold starts and a device-pair matrix on one desk, 2026-12-02

## In plain English

*Written as the session runs; this summary is replaced once the first block of attempts is
scored.*

This records an unattended bench session on the evening of 2026-12-02. The question: with the
code exactly as merged on `main`, do two devices that have been sitting idle find each other over
sound and exchange one short text each way, each with a receipt, within 90 seconds, with nobody
choosing anything by hand? Each attempt is counted, failures included, with the stage at which
it failed, and every microphone that can be recorded is recorded for the whole attempt.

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

Peer found at 4.9 to 35.2 s (median 15.1) and receipts at 51.0 to 91.6 s (median 69.9) at the
volume as found; at the lower volume, peer found at 5.4 to 104.0 s (median 16.8) and receipts at
51.4 to 140.6 s (median 72.1), counting only the receipts that arrived.

**Mac with Pixel at the lower volume is the one cell that mostly failed** (1 of 5). In every failure
the Pixel found the Mac within 12 s, and the Mac never decoded a whole frame from the Pixel. The
Pixel cannot connect without its own frames reaching the Mac, so the Mac-to-Pixel direction is
marked `protocol` by the rule above; its cause is the other direction. Offline, the batch decoder
of this commit run on the Mac's own continuous recording of D1 (`cold_start_offline.py`) finds
four of the Pixel's frames by their chirp, at a correlation about 70 times the median where full
volume gave about 450 (A1), and recovers no block from any of them. So that failure is at
demodulation, not acquisition. In D5 the frames got through after 104 s, too late. With the Mac at
50 % its own frames reached its own microphone about 13 dB lower than at 94 % (frame level over
one second, A1 against D1).

The other four failures are all **late**: every message arrived with its receipt, between 90.8 and
96.6 s. Each was a run where discovery took 22 to 42 s, at least one beacon interval longer than
usual. With the frame bearer every control message is a 4-second frame and the exchange needs about
55 s of airtime after both ends have found each other, so a 90-second deadline leaves about one
missed beacon of margin.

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

### Changes after the method was fixed, and runs that do not count

- 18:57, before A1: the script set phone volume with `media volume`, which does not exist on either
  phone; changed to `cmd media_session volume`.
- 19:59: the first try of the lower-volume half (D1 to F5) stopped each attempt within four seconds,
  before anything was played, because `cmd media_session volume --set` is accepted and ignored on
  the Pixel and the script refuses to run when the volume it reads back differs. Changed to
  `cmd audio set-volume`, which took effect on both phones, and the 15 attempts were run from
  20:00. The empty directories of the stopped tries (`b1-D1-20261202-195905` and the 14 after it)
  are kept.

## Device-pair matrix

*Not yet run.*

## What could not be run, and why

- **iPhones.** `xcrun devicectl list devices` shows D15P (iPhone 15 Pro Max, last connected
  2026-11-13) and D17P (iPhone 17 Pro Max, last connected 2026-10-23) as paired but
  `unavailable`. Neither appears on the Mac's USB bus at all (`ioreg -p IOUSB` lists both Android
  phones, hubs, a camera and an audio interface, and no iPhone), so the cause is not a lock screen
  or trust prompt, which would still enumerate: the phones are not connected by a working data
  cable, or are powered off. Blocked until someone at the bench connects them.

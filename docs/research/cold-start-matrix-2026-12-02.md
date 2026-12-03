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

*Filled in as attempts complete.*

## Device-pair matrix

*Not yet run.*

## What could not be run, and why

- **iPhones.** `xcrun devicectl list devices` shows D15P (iPhone 15 Pro Max, last connected
  2026-11-13) and D17P (iPhone 17 Pro Max, last connected 2026-10-23) as paired but
  `unavailable`. Neither appears on the Mac's USB bus at all (`ioreg -p IOUSB` lists both Android
  phones, hubs, a camera and an audio interface, and no iPhone), so the cause is not a lock screen
  or trust prompt, which would still enumerate: the phones are not connected by a working data
  cable, or are powered off. Blocked until someone at the bench connects them.

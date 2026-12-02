# Across desk air, 2026-11-30 and 2026-12-01: why registered profile 2 failed, what decodes, and the first transfers through the streaming adapters

## In plain English

Two phones lay near a MacBook Pro: a Moto G about 20 cm away and a Pixel 7a
about 63 cm away. Two of the library's registered signal settings were sent,
profile 2 and its scrambled twin, profile 7, and they recovered nothing at
those placements. This note records why, what did work, and the first
transfers through the new desk profiles and streaming audio adapters.

For the full frames of those two profiles the cause was the room. They leave
5 ms between symbols, and much of the sound was still arriving after that.
The other registered profiles were not sent. Settings that leave 43 to 171 ms
decoded at the same placements. Two more things decided whether a
frame came through: which of the Mac's two speakers played, and whether the
Pixel's two microphones were combined.

By the end of the night a Mac program sent data through its speaker and each
phone decoded it on the phone, and each phone sent data and a Mac program
decoded it from the microphone, with every block checked. It is not the
first time a phone decoded on the phone: the
[2026-11-22 file transfers](receiver-tracking-and-acoustic-acks-2026-11-22.md)
did that with research programs. It is the first time through the library's
streaming contexts and the desk profiles. That ran on a branch that combines
work not yet merged. It is one desk, two phones, a few
frames in each direction, and nothing moving. It qualifies nothing.

## Where the phones were

Two-way acoustic ranging (`scratch/garage/rangefind.py`, three runs each;
the limits of that number are in the
[2026-11-10 ranging note](live-two-microphone-link-and-ranging-2026-11-10.md)):

| Phone | Channel 0 | Channel 1 |
|---|---|---|
| Moto G (2026) | 20.2 to 20.4 cm | identical to channel 0: the phone reports one microphone on both |
| Pixel 7a | 61.7 to 64.3 cm | 235.3 to 237.3 cm, taken to be a reflection chosen as the first arrival, not a distance |

Nobody measured the placements by hand. Archives: `rangefind-moto-20261130-*`,
`rangefind-pixel-20261130-*`.

## Why registered profile 2 recovered nothing

The over-the-air screen of scrambled profile 7 and its parent, profile 2
(16-QAM rate 3/4, cyclic prefix 240 samples), recovered no block on either
phone ([NEGATIVE_FINDINGS entry 28](../NEGATIVE_FINDINGS.md)). On the Moto G
the frame was 31 to 40 dB above the room's noise in every band, so level and
distance were not the reason.

An independent analysis of the retained recordings (Codex, 2026-11-30; kept
in the local archive under `codex-debug-20261130/`) estimated each phone's
impulse response from one frame and predicted another. On the Moto G,
subtracting the predicted contribution of everything later than 240 samples
from the actual recording restored 75 of 75 blocks of both dense profile 2
controls, through the unchanged batch decoder, and keeping the response out
to 2,048 samples reproduced the failure. That test used the known
transmitted waveform and was run on the Moto G only. A second test did not
use it and was run on both phones: an inverse filter trained on one frame
and applied to the others recovered 300 of 300 dense control blocks on each
phone. The measured effective signal-to-interference ratio on the Moto G was
9.8 dB across the band, against 35 dB above noise.

That explains the dense frames. The screen's two unscrambled short records
also recovered nothing, and those fail in digital loopback with no room in
the path (entry 26).

The same analysis found a harness fault: `mac_to_android()` takes a
`channels_out` argument and never uses it, so the screen requested mono
playback without selecting or recording which of the Mac's speakers played.

## What decoded

`scratch/garage/ladder.py`, two frames per setting, all with a 300 Hz lower
edge, rate 1/2, 48 kHz. "Shipped" is the released decoder; "research" adds
the clock correction and coherent pilot fit of `scratch/garage/clock_offset.c`.
Counts are byte-verified blocks.

Mac to phone, band to 23 kHz:

| Setting (FFT / guard) | Moto G, shipped | Moto G, research | Pixel 7a, shipped | Pixel 7a, research, one microphone | Pixel 7a, research, both microphones |
|---|---|---|---|---|---|
| QPSK, 4096 / 2048 (43 ms) | 42/42 | 42/42 | 0/42 | 0/42 | 42/42 |
| QPSK, 8192 / 3072 (64 ms) | 44/44 | 44/44 | 0/44 | 35/44 | 44/44 |
| QPSK, 8192 / 4096 (85 ms) | 42/42 | 42/42 | 0/42 | 35/42 | 42/42 |
| 16-QAM, 8192 / 4096 | 84/84 | 84/84 | 0/84 | 0/84 | 84/84 |
| 16-QAM, 8192 / 8192 (171 ms) | 64/64 | 64/64 | 0/64 | 51/64 | 64/64 |
| 64-QAM, 8192 / 8192 | 95/96 | 96/96 | 0/96 | 0/96 | 82/96 |

Phone to Mac, band to 17 kHz except where stated:

| Setting | Moto G, shipped | Moto G, research | Pixel 7a, shipped | Pixel 7a, research |
|---|---|---|---|---|
| QPSK, 8192 / 4096 | 29/30 | 30/30 | 0/30 | 29/30 |
| QPSK, 8192 / 8192 | 22/22 | 22/22 | 10/22 | 22/22 |
| QPSK to 12 kHz, 8192 / 8192 | 16/16 | 16/16 | 10/16 | 16/16 |
| 16-QAM, 8192 / 8192 | 45/46 | 46/46 | 0/46 | 44/46 |

The research decoder's clock estimates were about 8 parts per million for the
Moto G and about 30 for the Pixel 7a, with opposite signs in the two
directions. Archives: `ladder-moto-20cm-20261130-*`,
`ladder-pixel-63cm-20261130-*`.

## Which speaker, and how many microphones

Each setting sent with the Mac's speakers arranged four ways, alternating,
twice (`ladder.py --speakers both,left,right,delay`). Research decoder.

Moto G, 16-QAM with an 85 ms guard, verified blocks of 84 in each of the two
passes:

| Arrangement | Released decoder | Research decoder |
|---|---|---|
| Both | 84, 44 | 84, 84 |
| Left only | 0, 0 | 64, 58 |
| Right only | 0, 84 | 84, 84 |
| Right delayed by 8 samples | 11, 19 | 84, 84 |

The research decoder's pilot error, as printed by the run, was 0.13 to 0.14
with the right speaker alone, 0.23 to 0.27 with the delayed pair and with
both in the second pass, and 0.50 to 0.58 with the left alone.

With QPSK and a 43 ms guard, left alone recovered 0 of 42 in both passes and
the other three arrangements recovered 42 of 42. On the Pixel 7a the
arrangement made little difference: with both microphones combined every
arrangement recovered 83 or 84 of 84 at 16-QAM, one microphone alone
recovered between 0 and 45, and the released decoder recovered none. Archives: `ladder-*-speakers-20261130-*`.

So on this desk the speaker decided the Moto G's result and the microphones
decided the Pixel 7a's. Neither was something the registered profiles or the
released decoder chose.

## The first on-device transfers

These ran on 2026-12-01 on the branch `integration/launch-push`. The three
`android-stream-smoke-*` runs record the checkout as `7edbe6f` with
uncommitted changes; `1cf7da9` then committed those changes, which were the
Android lookup of the desk profiles and the fix for the transmit command
described below, and the phone app was rebuilt between the downlink and
uplink runs. Neither commit is the exact build of every row. The branch
merges branches that were not on `main`: the streaming receiver
(PRs #135, #136), the Apple and Android audio adapters (#140, #142) and the
desk profiles (#137). They are a smoke test of that combination, not evidence
about `main`.

| Direction | Transmitter | Receiver | Profile | Frames | Blocks per frame |
|---|---|---|---|---|---|
| Mac to Moto G | host batch encoder, mono playback, speaker arrangement not selected | phone, C streaming receiver through JNI | 12 | 3 of 3 | 42/42 |
| Mac to Pixel 7a | host batch encoder, mono playback, speaker arrangement not selected | phone, as above | 12 | 3 of 3 | 42/42 |
| Moto G to Mac | phone, C streaming transmitter | host C streaming receiver | 14 | 3 of 3 | 11/11 |
| Pixel 7a to Mac | phone, C streaming transmitter | host C streaming receiver | 14 | 3 of 3 | 11/11 |
| Pixel 7a to Mac | phone, C streaming transmitter | `cyrinx-air-receive`, live from the microphone | 14 | 3 of 3 | 11/11 |
| Mac to Moto G | `cyrinx-air-send`, right speaker | phone, C streaming receiver | 12 | 3 of 3 | 42/42 |
| Mac to Pixel 7a | `cyrinx-air-send`, both speakers | phone, C streaming receiver | 12 | 3 of 3 | 42/42 |

Every transmitted frame had a received frame with the same payload hash. The
Pixel 7a also delivered one frame that matched nothing sent, described
below. In the last three rows neither end used a host decoder or encoder:
the Mac programs drive the C streaming contexts from the audio device. Fed
from a file, with no audio, the phones decoded profile 12 at 24.8 to 28.7
times real time on the Pixel 7a and 13.8 to 16.6 on the Moto G, and profile
14 at 47.0 to 53.5 and 26.3 to 31.1, by elapsed time, one and two channels
(`scripts/check-android-stream.py`).

Two defects showed up and are recorded where they are being fixed:

- The phone's transmit command reported failure after playing every frame,
  because it queried a released audio track. Fixed on PR #142.
- On the Pixel 7a the streaming receiver delivered a fourth frame for three
  sent: it began 735 samples after the third frame and 15 of its 42 blocks
  were valid. It was a reflection of the third frame. Reported on PR #135.

Archives: `android-stream-smoke-down-20261201-011321-95193`,
`android-stream-smoke-up-20261201-011537-99131`,
`android-stream-smoke-up-20261201-011637-2309`, `mac-tool-down-20261201`.

## What this does not show

- Any placement but this one, any motion, any other room or device.
- A sustained transfer, a session, discovery or acknowledgement.
- An iPhone or iPad at either end.
- The desk profiles' rate against the 2.0 benchmark: these frames carry
  2,816 bytes on the uplink or 10,752 bytes on the downlink in about four
  seconds.
- Why the Pixel 7a's second microphone ranges at 2.4 m.

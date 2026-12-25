# Examples and command-line tools

Small programs that show how to call Cyrinx, and tools for measuring it. Run them from the
repository root on a Mac with Swift installed. Most use no sound. The ones that play or record say so.

| I want to | Start with |
|---|---|
| Send messages from my own app | [Add Cyrinx to your app](../docs/ADD_TO_YOUR_APP.md) |
| Turn bytes into sound samples and back | [1](#1-encode-and-decode-in-memory) |
| Send bytes through the Mac's speaker, or receive them | [2](#2-play-and-receive-frames) |
| Have two devices find each other and swap a message | [3](#3-exchange-a-message-between-two-devices) |
| Measure how fast the streaming code runs | [4](#4-measure-the-streaming-code) |
| Read a diagnostic file | [5](#5-print-a-diagnostic-file) |
| Use the original session interface | [6](#6-the-original-session-interface) |

The terms used here are in the [glossary](../docs/GLOSSARY.md). A *profile* is a numbered set of
signal and decoder settings. A frame can be read only with the profile it was sent with. A two-way link
may use a different profile in each direction.

## 1. Encode and decode in memory

[`AdaptiveBulk`](AdaptiveBulk/main.swift) turns bytes into samples and decodes them again, asks which
speed suits three made-up sets of measurements, and prints advice such as moving a device. No sound.

```bash
swift run cyrinx-example-adaptive-bulk
```

## 2. Play and receive frames

[`AirSend`](AirSend) plays frames on the Mac's default output. [`AirReceive`](AirReceive) listens on
the default input. For each frame it finds, it writes the bytes to a `.bin` file and, to a `.mask`
file, a 1 or a 0 for each block: use only the blocks marked 1. A frame that could not be decoded gives
an empty `.bin`. `summary.txt` holds the totals, and the exit code is 0 when at least one frame had a
good block.

Both expect the audio device to run at 48 kHz and stop with an explanation when it does not. AirSend
can convert to the device's rate instead, with `--allow-resample`; AirReceive cannot. Details are in
[docs/APPLE_AUDIO.md](../docs/APPLE_AUDIO.md).

With `--dry-run` they write and read a WAV file instead, with no sound. **Without it AirSend plays
sound and AirReceive records from the microphone.**

```bash
swift run cyrinx-air-send --profile 12 --speakers both --bytes 1000 --frames 3 --dry-run /tmp/air-send.wav
swift run cyrinx-air-receive --profile 12 --out /tmp/air-rx --dry-run /tmp/air-send.wav
```

## 3. Exchange a message between two devices

[`AirLink`](AirLink/AirLink.swift) finds another device by sound, connects, sends a text or a file and
reports whether a receipt came back. It is experimental: see
[what has and has not been shown](../docs/LIVE_LINK.md#what-has-and-has-not-been-shown).

`--dry-run` joins two links inside one process over simulated sound. **Without it this plays and
records**, and the other device must be running a matching program at the same time: AirLink on
another Mac, or the `link` command of the [Android test app](../Apps/HIL/android/README.md).

```bash
swift run -c release cyrinx-air-link --dry-run --send-text "hello"
```

It exits with 0 when it received a message or got a receipt for one it sent, so 0 alone does not prove
that yours arrived: read the transfer lines it prints. It exits with 1 when neither happened or the
link failed, 2 when an argument, input file or audio device was refused, and 3 when it could not write
its output.

By default the Mac sends its data with profile 12 and listens for 14, which phones send, and for 12, which other Macs
send. So two Macs can exchange messages in simulation (`--dry-run --dry-run-peer mac`). No exchange between two
Macs with real sound is on record. Both devices need the same control sound: update both together, because the
default [changed on 2026-12-24](../docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes).

## 4. Measure the streaming code

Neither program makes a sound. The results describe this machine's processor, not a link.

[`StreamRxBench`](StreamRxBench/main.swift) feeds generated sound to the receiver in small pieces, as a
microphone would, and reports how many seconds of audio it handles per second of processor time.

```bash
swift run -c release cyrinx-stream-rx-bench --profile 3 --channels 1 --chunk 480
```

[`StreamTxBench`](StreamTxBench/main.swift) times each call that fills an output buffer against the
time that buffer lasts, and checks that no call allocates memory.

```bash
swift run -c release cyrinx-stream-tx-bench --profile 12 --messages 100 --buffer 256
```

## 5. Print a diagnostic file

[`DiagJSON`](DiagJSON/main.swift) checks a support bundle and prints it as JSON. The format is in
[docs/DIAGNOSTICS.md](../docs/DIAGNOSTICS.md).

```bash
swift run cyrinx-diag-json path/to/bundle.cxdiag > bundle.json
```

**Read the output before you share it.** Messages appear only as a length and a hash, and a short or
guessable message can be confirmed from its hash. Notes and audio device descriptions are free text,
printed as the app wrote them, so they can hold anything the app put there.

## 6. The original session interface

These use `CyrinxSession`, the first Cyrinx interface. It is kept for compatibility and is neither the
fast codec nor the newer link in section 3; see
[docs/LEGACY_TRANSPORT.md](../docs/LEGACY_TRANSPORT.md). The first four join two sessions in memory,
with no sound.

| Program | What it shows | Command |
|---|---|---|
| [`Loopback`](Loopback/main.swift) | One message between two sessions, and the labels that arrive with it | `swift run cyrinx-example-loopback` |
| [`Multiplex`](Multiplex/main.swift) | Messages on several streams between the same two sessions | `swift run cyrinx-example-multiplex` |
| [`LargePayload`](LargePayload/main.swift) | A 4,096-byte message, the largest allowed, split up and put back together | `swift run cyrinx-example-large-payload` |
| [`SimulationBench`](SimulationBench/main.swift) | How the session changes speed when fed invented signal readings, with results as JSON. No sound is simulated | `swift run cyrinx-sim-bench --profile quiet --out artifacts/bench/sim-quiet.json` |

[`AndroidHIL`](AndroidHIL/main.swift) is the Mac side of a test with the
[Android test app](../Apps/HIL/android/README.md). **Without `--fixture-wave` it plays and records
sound**, and it can change the audio devices' sample rate while it runs.

```bash
swift run cyrinx-example-android-hil --role master --duration 30 --send-interval-ms 700 --reliable-every 4
# other settings to try when frames are missed (use the same symbol length at both ends):
swift run cyrinx-example-android-hil --role master --duration 30 --dcss-symbol-samples 1024 --sync-threshold 0.30
# write the sound to a file for the Android app's decode_file command, with no sound played:
swift run cyrinx-example-android-hil --fixture-wave /tmp/cyrinx_wave_f32le.bin --fixture-payload-text "fixture-mac-to-android"
```

For testing a Mac with an iPhone, see [Apps/HIL/README.md](../Apps/HIL/README.md).

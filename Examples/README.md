# Examples and command-line tools

Small programs that show how to call Cyrinx, and tools for measuring it. Run them from the
repository root on a Mac with Swift installed. Most use no sound. The ones that play or record say so.

| I want to | Start with |
|---|---|
| Turn bytes into sound samples and back | [1](#1-encode-and-decode-in-memory) |
| Send bytes through the Mac's speaker, or receive them | [2](#2-play-and-receive-frames) |
| Have two devices find each other and swap a message | [3](#3-exchange-a-message-between-two-devices) |
| Measure how fast the streaming code runs | [4](#4-measure-the-streaming-code) |
| Read a diagnostic file | [5](#5-print-a-diagnostic-file) |
| Use the original session interface | [6](#6-the-original-session-interface) |

The terms used here are in the [glossary](../docs/GLOSSARY.md). A *profile* is a numbered signal
format; both ends must use the same one for a frame to be read.

## 1. Encode and decode in memory

[`AdaptiveBulk`](AdaptiveBulk/main.swift) turns bytes into samples and decodes them again, asks which
speed suits three made-up sets of measurements, and prints advice such as moving a device. No sound.

```bash
swift run cyrinx-example-adaptive-bulk
```

## 2. Play and receive frames

[`AirSend`](AirSend) plays frames on the Mac's default output. [`AirReceive`](AirReceive) listens on
the default input and writes one file for each frame it decodes. Both need the audio device to run at
48 kHz and stop with an explanation when it does not. Details are in
[docs/APPLE_AUDIO.md](../docs/APPLE_AUDIO.md).

With `--dry-run` they write and read a WAV file instead, with no sound. **Without it they play and
record.**

```bash
swift run cyrinx-air-send --profile 12 --speakers both --bytes 1000 --frames 3 --dry-run /tmp/air-send.wav
swift run cyrinx-air-receive --profile 12 --out /tmp/air-rx --dry-run /tmp/air-send.wav
```

## 3. Exchange a message between two devices

[`AirLink`](AirLink/AirLink.swift) finds another device by sound, connects, sends a text or a file and
reports whether a receipt came back. It is experimental: see
[what has and has not been shown](../docs/LIVE_LINK.md#what-has-and-has-not-been-shown).

`--dry-run` joins two links inside one process over simulated sound. **Without it this plays and
records**, and the other device must be running it, or the Android app's `link` command, too.

```bash
swift run -c release cyrinx-air-link --dry-run --send-text "hello"
```

It exits with 0 when a message was delivered, 1 when none was, 2 when an argument or the audio device
was refused, and 3 when an output file could not be written.

By default the Mac sends profile 12 and listens for profile 14, which matches an Android phone's
defaults. Two Macs on these defaults cannot read each other's frames, and no exchange between two Macs is on
record.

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

[`DiagJSON`](DiagJSON/main.swift) checks a support bundle and prints it as JSON. The output never
includes message contents. The format is in [docs/DIAGNOSTICS.md](../docs/DIAGNOSTICS.md).

```bash
swift run cyrinx-diag-json path/to/bundle.cxdiag > bundle.json
```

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

[`AndroidHIL`](AndroidHIL/main.swift) is the Mac side of a test with the Android bench app. **It plays
and records sound.**

```bash
swift run cyrinx-example-android-hil --role master --duration 30 --send-interval-ms 700 --reliable-every 4
# settings that can help when frames are missed:
swift run cyrinx-example-android-hil --role master --duration 30 --dcss-symbol-samples 1024 --sync-threshold 0.30
# write the sound to a file for the Android app's decode_file command, with no sound played:
swift run cyrinx-example-android-hil --fixture-wave /tmp/cyrinx_wave_f32le.bin --fixture-payload-text "fixture-mac-to-android"
```

For testing a Mac with an iPhone, see [Apps/HIL/README.md](../Apps/HIL/README.md).

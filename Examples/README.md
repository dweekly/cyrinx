# Cyrinx Samples

These samples are intended as copyable invocation patterns for agents and developers.

## 1) Basic Loopback

Demonstrates:
- create two sessions
- link in-memory transport
- send one stream message with `.fin`
- receive metadata (`streamID`, `priority`, `flags`)

```bash
swift run cyrinx-example-loopback
```

## 2) Multiplexed Streams

Demonstrates:
- send interleaved payloads on multiple `streamID`s
- use different priorities
- consume and inspect stream metadata

```bash
swift run cyrinx-example-multiplex
```

## 3) Large Payload / Fragmentation

Demonstrates:
- send 4096-byte payload
- verify transport-level fragmentation/reassembly
- validate payload integrity with checksum

```bash
swift run cyrinx-example-large-payload
```

## 4) Deterministic Simulation Benchmark

Demonstrates:
- deterministic channel profile replay
- machine-readable benchmark JSON output
- profile-driven ARC behavior observation

```bash
swift run cyrinx-sim-bench --profile quiet --out artifacts/bench/sim-quiet.json
```

## 5) macOS <-> Android HIL CLI

Demonstrates:
- live macOS acoustic endpoint for Android HIL app interop
- periodic best-effort + reliable probe traffic
- streaming diagnostics and inbound payload logs

```bash
swift run cyrinx-example-android-hil --role master --duration 30 --send-interval-ms 700 --reliable-every 4
# robust tuning knobs:
swift run cyrinx-example-android-hil --role master --duration 30 --dcss-symbol-samples 1024 --sync-threshold 0.30
# offline fixture waveform for Android decode_file:
swift run cyrinx-example-android-hil --fixture-wave /tmp/cyrinx_wave_f32le.bin --fixture-payload-text "fixture-mac-to-android"
```

## Notes

- These are transport/simulation examples using `CyrinxSession.linkInMemory`.
- They do not require real audio hardware.
- For live device testing, use the paired macOS+iOS HIL scaffold in `/Users/dew/dev/cyrinx/Apps/HIL/README.md`.

## 6) Adaptive Bulk PHY

Demonstrates:
- bulk-PHY `BulkPHY.encode`/`decode` round trip (digital loopback)
- `recommendMCS` choosing the MCS tier for clean / contact / reverberant channels
- `repositioningAdvice` turning channel metrics into a human hint

```bash
swift run cyrinx-example-adaptive-bulk
```

## 7) Streaming Receiver Throughput

Demonstrates:
- feeding `cyrinx_stream_rx` fixed-size chunks the way an audio callback would
- running the worker after every chunk and draining decoded frames
- real-time factor (audio seconds per thread CPU second) on generated frames

```bash
swift run -c release cyrinx-stream-rx-bench --profile 3 --channels 1 --chunk 480
```

## 8) Over-the-air send and receive (Apple PCM adapter)

Demonstrates:
- the C streaming transmitter rendering through the Mac's default output, with per-speaker routing
- the C streaming receiver decoding from the default input, one line and one payload file per frame
- device, rate and channel reporting, and refusal of a device not at 48 kHz

`--dry-run` renders to, or decodes from, a WAV file through the same real-time bridge and uses no audio IO. Without it these play and record sound; see [docs/APPLE_AUDIO.md](../docs/APPLE_AUDIO.md).

```bash
swift run cyrinx-air-send --profile 12 --speakers both --bytes 1000 --frames 3 --dry-run /tmp/air-send.wav
swift run cyrinx-air-receive --profile 12 --out /tmp/air-rx --dry-run /tmp/air-send.wav
```

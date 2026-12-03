# Apple PCM adapter (C3-14)

## In plain English

The C core can now encode and decode a live stream of audio: the streaming transmitter turns queued messages into samples, and the streaming receiver finds and decodes frames in samples handed to it a few milliseconds at a time. This adapter connects those two C pieces to a Mac's speakers and microphone. The operating system's audio threads only copy samples in and out through a small C bridge; a separate worker does all the decoding and encoding. The adapter reports which devices, sample rates and channels it used, and every lost or out-of-order stretch of input, instead of quietly working around them.

It is experimental. Everything below was tested with fake audio devices on generated audio, on a Mac, with no speaker or microphone in use. Nothing here has been measured over the air; two command-line tools, `cyrinx-air-send` and `cyrinx-air-receive`, exist so that it can be.

## Pieces

| Piece | Where | What it does |
|---|---|---|
| `StreamTransmitter`, `StreamReceiver` | `Sources/Cyrinx/StreamPHY.swift` | Handles on `cyrinx_stream_tx_t` and `cyrinx_stream_rx_t`. Values and errors pass C codes through unchanged (`StreamStatusError.code`). No signal processing or policy. |
| Real-time bridge | `Sources/CCyrinxAudioBridge` (C, internal to the package) | The code an audio callback runs: planar input to `cyrinx_stream_rx_push`, device-time jumps to `cyrinx_stream_rx_declare_gap`, `cyrinx_stream_tx_render` to the selected output channels. Counts what it sees with C11 atomics. The Core Audio callbacks themselves are C functions here, so no Swift code runs on an audio thread. |
| `StreamAudioPump` | `Sources/Cyrinx/AppleAudio/StreamAudioPump.swift` | Portable core: the two contexts joined to the bridge. `capture` and `render` are the real-time entries; `service()` is the worker step. Usable without any audio API, for example to replay a file. |
| `StreamAudioRoute` | `Sources/Cyrinx/AppleAudio/StreamAudioRoute.swift` | Plans which device channels feed the receiver and which speakers carry the signal, and refuses what the device cannot do. |
| `StreamAudioLink` (macOS) | `Sources/Cyrinx/AppleAudio/StreamAudioLink.swift`, `CoreAudioDevice.swift` | An actor driving the default input and output devices through two AUHAL units, servicing the pump every 10 ms and publishing `StreamAudioEvent`s. |

The plan (ADR 0004) puts the adapter in its own `CyrinxAppleAudio` module. It sits in `Cyrinx` for now because the API inventory checker extracts only that module, and every new public symbol must be inventoried; the move waits for the checker.

## Threads and isolation

| Thread | Calls | Must not |
|---|---|---|
| Core Audio input callback | `cyrinx_audio_bridge_input_proc`: `AudioUnitRender` into preallocated buffers, then the bridge's capture (receiver producer role) | allocate, lock, log, decode |
| Core Audio output callback | `cyrinx_audio_bridge_output_proc`: the bridge's render (transmitter render role) | allocate, lock, log, encode |
| Property listeners (any thread) | `cyrinx_audio_bridge_post_notice`: one atomic OR | anything else |
| `StreamAudioLink` actor | configuration, `service()` (receiver worker role, transmitter control role: process, drain, prepare, poll), notice handling, `send`, `cancel` | touch the audio units' buffers |

The Swift types are `Sendable` by isolation, not by annotation: `StreamTransmitter`, `StreamReceiver` and `StreamAudioPump` are not `Sendable` and live inside the actor (or one thread of an application's choosing); the actor is `Sendable`. The pointers that cross to the audio threads are passed through Core Audio's C refCon, outside Swift's checking, which is what the C contexts' two-role contracts allow. No `@unchecked Sendable` appears in the adapter.

Device IO is stopped (`AudioOutputUnitStop`, synchronous) before any configuration change, and the bridge is disarmed before stop, so no callback runs while the worker reconfigures or destroys a context.

## What the application must do

- Own the audio session. On macOS the link uses the system default input and output devices as they are; it never changes the default device, its sample rate, or the volume. The terminal or app running it needs microphone permission (System Settings, Privacy and Security, Microphone) for capture.
- Choose the speakers. `SpeakerRouting` is `.left`, `.right` or `.both`; the default is `.both`. On 2026-11-30 one phone at the acoustic bench decoded cleanly from a Mac's right speaker alone and failed from its left speaker alone, so a caller who knows the geometry should choose. Non-selected channels get silence.
- Choose the capture layout. `CaptureLayout.automatic` (default) uses the device's preferred stereo pair, primary first, when the device has two or more input channels, otherwise its one channel; `.mono` uses one channel; `.stereo` refuses a one-channel device. The realized channels are in the route.
- Read `events`. It buffers at most `eventBufferLimit` (default 256) events and then drops the newest, counting them in `report().eventsDropped`; the worker never blocks on a slow reader. A reader that goes away is recorded as `consumerGone`; the link keeps running.
- Keep the queue fed and read outcomes. `send` returns a message handle when the C transmitter accepted it; `.transmit` events then say when its first and last samples were handed to the output and whether it completed or was cancelled. Completion means the samples went to the device, not that anyone received them.

## Rates and resampling

Every registered profile runs at 48 kHz, and 48 kHz native is the only qualified path. Planning refuses an input device at another rate (`sampleRateMismatch`). Input resampling is not implemented. For output, `allowOutputResampling` lets the AUHAL unit convert 48 kHz to the device rate; the route then reports `outputResampledTo` and its summary says `resampling=output 48000->R by Core Audio`. No resampler is used silently.

## What is recorded

`StreamAudioLink.report()` returns the lifecycle (idle, running, interrupted, stopped, failed with a reason, closed; the last 64 transitions), the route (device names, UIDs, transport, nominal rates, channel counts, preferred stereo pairs, capture channels, speaker channels, resampling), counts of route, rate, overload, interruption and device-loss notices, the C receiver and transmitter snapshots, and the bridge counters:

- capture: callbacks, frames, largest callback, ingress-full calls, device-time jumps and their frames, backward steps, requested breaks, frames delivered while disarmed, unreadable calls (missing channel or `AudioUnitRender` error), clipped samples per receiver channel (|x| >= 1), non-finite samples, and stereo callbacks whose two channels were bit-identical (a duplicated, not a second, microphone);
- render: callbacks, frames, largest callback, frames rendered as silence while disarmed, transmitter errors, samples beyond full scale.

## Discontinuities

The bridge tracks the device time of each input callback. A forward jump is declared to the receiver as that many missing frames; a backward step or overlap is a zero-length break; frames delivered while the bridge is disarmed are declared when it is re-armed. The receiver turns each into a GAP event with an exact range and never delivers a frame spanning it. A route change, rate change, device loss or interruption end restarts IO on the newly planned route with a requested break; a route the existing receiver cannot use (another rate, fewer channels than it was built for) stops the link with `failed` and a reason rather than adapting.

## Tests

Two Swift Testing suites, digital and hardware-free:

- `StreamAudioAdapterTests`: a generated mono or stereo capture fed through the bridge in seeded irregular buffer sizes yields frame for frame the batch decoder's payload, validity, receiver and reason; rendered output in irregular sizes equals the batch reference bit for bit on the routed channel(s) and is silent elsewhere, for left, right and both; exact gap ranges for device-time jumps, backward steps, disarmed spans and requested breaks; ingress overflow reported as contiguous exact gaps; clipping, non-finite, duplicated-channel and missing-channel counting; route planning refusals; mid-frame cancellation with the exact rendered range; and zero allocator calls on the calling thread for capture and render with both contexts attached (with a negative control).
- `StreamAudioLinkTests`, with a fake device: capture and render on two threads concurrent with the worker match the batch references; stop and restart declares the stopped interval exactly; a compatible route change restarts and reports the new route, an incompatible one fails with a reason; interruption stops and resumes; layout refusals; a departed consumer and a full event buffer are recorded without blocking.

`./scripts/test-sanitizers.sh` runs both under AddressSanitizer and ThreadSanitizer.

## Command-line tools

```sh
# Device discovery and a render to a file; plays nothing.
swift run cyrinx-air-send --profile 12 --speakers both --bytes 1000 --frames 3 --dry-run /tmp/air-send.wav
# Decode a file through the same bridge; records nothing.
swift run cyrinx-air-receive --profile 12 --out /tmp/air-rx --dry-run /tmp/air-send.wav

# Acoustic bench only: these play and record.
swift run -c release cyrinx-air-send --profile 8 --speakers right --bytes 27392 --frames 5
swift run -c release cyrinx-air-receive --profile 8 --seconds 60 --out /tmp/air-rx
```

Both print the profile, the realized devices, rates, channel layouts and resampling, refuse a device not at the profile rate (exit 2), and print one line per frame. `cyrinx-air-send` prints each frame's SHA-256 over the whole zero-filled frame payload; `cyrinx-air-receive` writes `frame-NNNNNN.bin` (payload), `.mask` (one `1`/`0` per block) and `summary.txt`, prints the same SHA-256, and exits 1 when no frame decoded a valid block. Without `--profile`, send uses profile 12 and receive profile 14 when the registry has them, otherwise profile 8, and says which.

## Not done

- Any over-the-air run: the tools have been run only as far as device discovery and file dry runs.
- The iOS path (RemoteIO, `AVAudioSession` category, interruption and route-change observers). The device protocol and the bridge's C callbacks are written for it; nothing iOS-specific is built.
- Input resampling, and measured latency, CPU, dropout and thermal traces on a device (C3-16).
- Permission denial is not modelled or tested. The expectation, not verified here, is that a denied microphone on macOS delivers silence rather than an error, which the adapter could not tell from a quiet room.
- A batch-decoder behavior the adapter exposes: with two input channels whose primary is silent and secondary carries the frame, `cyrinx_batch_decode_v2` (and so the streaming receiver) selects the primary and recovers no block, measured in a digital loopback of profile 8. A stereo capture with one dead microphone therefore decodes nothing unless captured as mono from the live channel. The same applies to dry runs: a file written with `--speakers right` has a silent left channel, and `cyrinx-air-receive --dry-run` on it decodes no block (measured 2026-12-01: three frames found, 0/107 blocks each); with `--speakers both` all three frames decode 107/107 and their SHA-256 values equal the sender's.

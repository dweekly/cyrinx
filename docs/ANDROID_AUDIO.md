# Android audio adapter (C3-15)

## In plain English

Android phones can now run the Cyrinx modem themselves. A small Android library,
`cyrinx-audio`, compiles the project's C core for the phone and connects it to the phone's
microphone and speaker. When receiving, one thread copies microphone samples into the C
receiver and another thread asks the C receiver for decoded frames; when sending, the C
transmitter makes the sound and a thread hands it to the speaker. The Kotlin code moves samples
and events and records what the phone's audio system did; every modem decision (finding a
frame, demodulating it, checking blocks, choosing between the two microphones) is made by the
same C code the Mac runs. The older Kotlin modem in the HIL app is untouched and is not used by
this path.

What has been measured is digital: the same recorded or generated audio, fed from a file
through the phone's copy of this path, produces exactly the same frames as the Mac's C decoder,
on a Pixel 7a and a Moto G (2026), and the phones decode faster than real time (figures below).
That is replay evidence, not over-the-air evidence.

Over the air, both phones have used this library on one desk. On 2026-12-01, on a branch before the
merge, each received all three frames a Mac sent and sent three back, every block intact. The Pixel
also reported a fourth frame that was an echo, and the phone's send command wrongly reported
failure; both have since been fixed
([desk session](research/desk-distance-2026-11-30.md)). On 2026-12-02, from `main`, it carried the
phone's side of the [cold-start study](research/cold-start-matrix-2026-12-02.md): both devices got
the other's text and a receipt within 90 seconds in 23 of 30 attempts, but in only 1 of 5 between the
Mac and the Pixel at half volume. On 2026-12-24 the two phones, lying still on the same desk, exchanged and
confirmed a short text each way in all 43 cold starts of the
[garage study's](research/garage-short-sounds-2026-12-24.md) three main series, over several builds. All
of this is one desk in one room, with these two phones.

The HIL commands that drive this library are a debug-build bench tool, not part of the SDK.

## Supported ABIs and build

The library module is `Apps/HIL/android/cyrinx-audio` (namespace `com.dweekly.cyrinx.audio`,
min SDK 26). Gradle builds `libcyrinx_audio.so` with NDK 27.2.12479018 and CMake 4.1.2 for
`arm64-v8a`, `armeabi-v7a`, `x86_64` and `x86`, from the files in `Sources/CCyrinx` (no copies),
with KISS FFT in double precision as on the host, flexible page sizes, and `-O2` in every build
type. Only arm64-v8a has been run on a phone; the other three are compiled, and
`scripts/check-abi-layout.py` checks the C structure layouts on all four.

The JNI file is `src/main/cpp/cyrinx_audio_jni.c`. Each Kotlin native function makes one C call
plus bounded copies.

## Kotlin API

| Type | Role |
|---|---|
| `CyrinxProfiles.get(id)` | a registered v2 profile: rate, frame samples, payload bytes, blocks, identity |
| `NativeRxEngine(profile, channels, RxLimits)` | one `cyrinx_stream_rx` context |
| `NativeTxEngine(TxLimits)` | one `cyrinx_stream_tx` context |
| `AudioRecordCapture.open(context, CaptureRequest)` | microphone with an explicit source |
| `AudioTrackRender.open(RenderRequest)` | mono speaker output |
| `FilePcmCapture`, `FilePcmRender` | float32 files in place of audio, for tests |
| `ReceiveStream(engine, capture, ReceiveOptions)` | capture and worker threads; `start`, `poll`, `stop`, `restart`, `close`, `report` |
| `TransmitStream(engine, render, TransmitOptions)` | control and writer threads; `start`, `send`, `poll`, `flush`, `stop`, `close`, `report` |
| `RxEvent.Frame` / `RxEvent.Gap` | payload, ordered block validity, sample positions, selected receiver and reason, metrics; or a lost range |
| `TxEvent` | accepted, first and final sample, completed or cancelled, with clock positions |
| `VolumeTransaction(MediaVolumeControl(context))` | explicit, confirmed, restorable media volume |

A minimal receiver:

```kotlin
val profile = CyrinxProfiles.get(8)
val capture = AudioRecordCapture.open(context, CaptureRequest(profile.sampleRate, channels = 2))
val rx = ReceiveStream(NativeRxEngine(profile, 2), capture)
rx.start()
val event = rx.poll(1000) // RxEvent.Frame or RxEvent.Gap, in stream order
rx.close()
```

## Threads

The C contexts declare their thread roles (`cyrinx_stream_rx.h`, `cyrinx_stream_tx.h`); the
adapter gives each role one thread.

| Thread | Calls | Does not |
|---|---|---|
| `cyrinx-rx-capture` | `AudioRecord.read` into one direct buffer, `rxPush`, `rxDeclareGap` | allocate, create JNI objects, process, log |
| `cyrinx-rx-worker` | `rxProcess`, `rxDrain`, `rxSnapshot`; a final zero-frame push after capture ends | read audio |
| `cyrinx-tx-control` | `txEnqueue`, `txPrepare`, `txPollEvent`, `txSnapshot` | render |
| `cyrinx-tx-writer` | `txRender` into one direct buffer, `AudioTrack.write` | allocate, create JNI objects, enqueue |

The direct buffer's address is bound to the native handle once, before the loop starts
(`rxBindBuffer`, `txBindBuffer`); PCM16 conversion scratch is allocated then too. After that the
capture and writer loops touch only primitives, the preallocated `AudioTimestamp` and a
primitive ring of discontinuity records. `TransmitStream.send` may be called from any thread
except the control thread: it queues a command, and the control thread makes the C call.
Create, reset and destroy run only while both threads of a stream are stopped. The JVM tests
check which thread makes each call.

Queues:

| Queue | Capacity | When full |
|---|---|---|
| Kotlin receiver events | 64 (`ReceiveOptions.eventQueueCapacity`) | the worker stops draining the C queue, so `process` stops and capture fills the C ingress ring, whose overflow is an exact gap event; no event is dropped |
| C ingress ring | 2 s at the profile rate by default | overflow gap with the exact range (C contract) |
| Discontinuity ring | 256 records | further records counted as dropped from the ring |
| Transmit commands | 64 | `send` throws `CyrinxException(BUSY)` |
| C transmit queue | 8 messages by default | `send` throws `CyrinxException(BUSY)` (`CYRINX_STREAM_TX_STATUS_QUEUE_FULL`) |
| `AudioTrack` playback queue | 2 times the platform's minimum buffer, growing to 4 | the writer blocks; see "Playback delay" |

## Audio source and format choice

Capture asks for `UNPROCESSED` first, because the platform applies no gain control, noise
suppression or echo cancellation to it. If the platform reports
`PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED` false, or the source fails to initialize, it tries
`VOICE_RECOGNITION`, then `MIC`, unless `allowSourceFallback` is false. Every attempt is
recorded, and `describe()` reports the requested and realized source. Float PCM is preferred,
PCM16 is the fallback, converted to float in C. The sample rate and channel count are never
changed: a realized rate or channel count different from the request is an error, not a silent
resample or downmix. Two channels are interleaved, the first channel is the receiver's primary.

On the Pixel 7a and the Moto G of the garage bench the property is false, so both use `VOICE_RECOGNITION`.
REAL SOUND, 2026-12-25, two 12-second recordings per phone and source with the other phone playing noise (made with the
test app at 48 kHz, two channels): the Pixel's channels were two different microphones with either source, 0.40 ms apart, and the
sound stood 48 to 49 dB above the background from 3 to 20 kHz with either; `UNPROCESSED` was only about 16.5 dB quieter.
The Moto's two channels were one and the same microphone with either source, and `VOICE_RECOGNITION` stood
about 4 dB further above the background. One position in a quiet garage; echo and distortion were not compared.

Recorded with each stream: realized source, encoding, rate, channel mask and index mask, buffer
size in frames, audio session, routed device at start and now, the platform frame position
(`AudioRecord.getTimestamp`), and every discontinuity: short reads, read errors, routing
changes, ingress overflow, and the timestamp overrun estimate.

Discontinuity handling on capture:

- a read error declares a zero-length break; `ERROR_DEAD_OBJECT`, or ten consecutive errors,
  fails the stream;
- a short read declares a zero-length break before the next samples, and none at the end of a
  finite input;
- when capture ends, by `stop` or at the end of a file, the receiver is told so with a zero-length
  break that is not reported as a gap: it then decodes a last frame at once, which otherwise waits
  for the 512 samples after it;
- a routing change declares a zero-length break;
- the timestamp estimate declares missing frames when the platform's frame position runs ahead
  of the frames read by more than one buffer plus one read. That count is a lower bound: the
  break is reported, the number of lost frames may be larger.

Output is a mono `AudioTrack` with `USAGE_MEDIA`. Android reports a routed output device but
cannot prove which physical transducer plays; `describe()` records what it reports and nothing
more. Short writes, write errors, routing changes and increases in `AudioTrack.underrunCount`
are recorded.

## Playback delay

Sound handed to `AudioTrack` waits behind what is already queued, so the queue's length is
delay in every exchange. `RenderRequest.bufferMultiple` sets it in units of
`AudioTrack.getMinBufferSize`; `maxBufferMultiple` sets the space allocated. The queue starts
at 2 times the minimum. When `underrunCount` has risen since the last write, the adapter asks
for one minimum more (`PlaybackQueue`), up to 4 times, and it never asks for less on the same
track. Android may grant another size or refuse, and may lengthen the queue itself on a new
route. Writes are 480 frames (10 ms) by default.

The track asks for `PERFORMANCE_MODE_LOW_LATENCY`. Without a request, Android can put a media
track with a long buffer on a power-saving output, which adds delay of its own; both test phones
did. The request is a hint: on some routes or devices it is not granted, and `performance_mode`
in `describe()` says what was.

`describe()` reports the minimum, the limit at the start and now, the allocated space, how often
the limit was raised, the underruns and the performance mode. `link` writes this under `render`
in `NAME.summary.json` and prints `output_underruns` and `queue_frames` in its last log line;
`stream_tx` has it in `report.render`.

Measured on 2026-12-24, phones in the garage at full media volume, 20 frames of profile 14 per
run, one phone sending and the other decoding. The delay is from handing a sample to
`AudioTrack` to its arrival in the sender's own microphone recording, so it includes the
microphone side. Every run had 0 underruns and 20 of 20 frames decoded.

| Queue | Mode | Pixel 7a | Moto G (2026) | Runs per phone |
|---|---|---:|---:|---:|
| 4 times the minimum, as before | not asked | 475, 468 ms | 494, 492 ms | 2 |
| 2 times | not asked | 332, 313 ms | 322, 323 ms | 2 |
| **2 times, the default now** | low latency | **280, 269 ms** | **206, 201 ms** | 2 |
| 1 time | not asked | 228 ms | 228 ms | 1 |
| 1 time | low latency | 189 ms | 127 ms | 1 |

Without the low-latency request both phones put the track on the deep-buffer output; with it, on
the fast output (`dumpsys media.audio_flinger`). The recorded level was the same within 0.3 dB.
The delays rest on log times, and repeats differed by up to 19 ms.

Three cold-start exchanges with `link`, where each phone also listens, decodes and records while
it plays, passed with 0 underruns and an unchanged queue over about 110 to 120 s of playback each.
The delay in them was 285 ms on the Pixel and 209 ms on the Moto (medians of 3), against 437 and
483 ms with the old queue. From finding each other to the second receipt took 55.3 to 55.5 s,
against 56.3 to 56.5 s in five exchanges with the old queue and the same signals.
In each, the Pixel also counted one damaged frame. The one examined was the Moto's last
transmission, cut off when its run ended, after both receipts.

One time the minimum also played without a gap in these runs, and would save about 80 ms more.
It is not the default, because it has one run per phone and none with the phone decoding too.
No underrun happened on a phone, so growth after one is covered by tests with a stand-in for
the track only. Bluetooth and wired outputs were not tried.

Volume: nothing in the library changes volume on its own. `VolumeTransaction.apply(index)`
records the prior media index, sets the new one and reads it back (a mismatch restores the
prior index and throws); `restore()` puts it back and confirms it. The `stream_tx` command uses
it only when given `media_volume`.

## R8 and ProGuard

The library ships `consumer-rules.pro`, applied to any app that depends on it, R8 full mode
included: `com.dweekly.cyrinx.audio.CyrinxNative` and every native method in the package keep
their names, because the JNI functions are bound by name. Nothing else is reflected on.

## HIL commands (debug builds only)

The HIL app's activity is exported, so any app on the phone can send it an intent. The stream
commands record the microphone and play sound, so they run only in a debuggable build and
otherwise log `refused`. File names they take are confined to the app's own files directory:
absolute paths, `..` and symbolic links that leave it are refused. The host puts input files
there with `adb shell run-as`. The app's older commands (`rec_pcm`, `play_pcm`, `playrec_pcm`,
`bulk_decode` and the file commands) follow the same rules, except that the ones that read a file
also take it from `/data/local/tmp`.

| Command | Does |
|---|---|
| `stream_rx --es action start\|stop\|status` | decode the microphone continuously; per frame one log line with the block mask and payload SHA-256; `NAME.events.jsonl`, `NAME.payloads.bin`, `NAME.summary.json` |
| `stream_tx` | send `frames` generated payloads (`seed`, `payload_bytes`) or a file (`path`) with `profile`, to `sink=speaker` or `sink=file` (`NAME.f32`); `NAME.tx.jsonl`, `NAME.tx.summary.json`; optional `media_volume` |
| `link`, `stream_tx` queue options | `queue_multiple`, `queue_max_multiple` (times the platform minimum), `performance_mode` (0 none, 1 low latency, 2 power saving), for measurements |
| `stream_file` | decode a float32 file through the same JNI path; reports worker CPU time and real-time factors |
| `stream_selftest` | lifecycle checks on the native path with files |
| `stream_profiles` | list registered profiles |

Payloads come from a generator shared by the app (`StreamPayloads.kt`) and the host
(`scripts/android_stream.py`), so the host checks bytes by hash with no signal processing.

## Measured on the phones

`scripts/check-android-stream.py` (file-fed, no audio), on 2026-12-01:

```sh
.venv/bin/python scripts/check-android-stream.py --serial 38291JEHN00306 --serial ZT4226T9HB --install \
    --bench-profile 8 --bench-profile 3 --bench-profile 9
```

Parity: generated profile 8 frames (three, mono and two-channel, with low added noise), the
retained `registered-8-sparse.f32` fixture and two profile 3 frames, decoded on each phone
through `stream_file`. On both phones every frame equals the host's batch decode of the same
window in status, receiver, reason, block counts, ordered mask, payload bytes and identity; the
largest metric difference was 6.2e-17 (tolerance 1e-9); frame and window positions equal the
host's own streaming decode; every generated frame carries its transmitted payload. Transmit:
three profile 8 frames rendered by each phone's streaming transmitter to a file were
sample-identical to host batch encodes (largest difference 0) and decode to their payloads.

Throughput: ten frames per run fed as fast as the worker consumed them, in 480-frame reads.
The real-time factor is audio seconds over the worker thread's CPU seconds (detection, decode,
drain and snapshot); "wall" divides by elapsed time from start to the worker's end, file reading
included. One run each.

| Phone | Profile | Channels | Audio | Worker CPU | Real-time factor | Wall |
|---|---|---|---|---|---|---|
| Pixel 7a | 8 | 1 | 34.0 s | 1.31 s | 26.0x | 22.8x |
| Pixel 7a | 8 | 2 | 34.0 s | 1.38 s | 24.6x | 21.7x |
| Pixel 7a | 3 | 1 | 34.0 s | 1.26 s | 26.9x | 23.5x |
| Pixel 7a | 3 | 2 | 34.0 s | 1.35 s | 25.1x | 22.1x |
| Pixel 7a | 9 | 1 | 48.3 s | 2.00 s | 24.2x | 21.4x |
| Pixel 7a | 9 | 2 | 48.3 s | 2.12 s | 22.8x | 20.3x |
| Moto G (2026) | 8 | 1 | 34.0 s | 1.97 s | 17.2x | 15.6x |
| Moto G (2026) | 8 | 2 | 34.0 s | 2.18 s | 15.6x | 14.3x |
| Moto G (2026) | 3 | 1 | 34.0 s | 2.00 s | 17.0x | 15.4x |
| Moto G (2026) | 3 | 2 | 34.0 s | 2.16 s | 15.7x | 14.4x |
| Moto G (2026) | 9 | 1 | 48.3 s | 3.02 s | 16.0x | 14.5x |
| Moto G (2026) | 9 | 2 | 48.3 s | 3.23 s | 14.9x | 13.7x |

These are digital-input figures for the receive path. They exceed the 4x the plan asks of the
Pixel 7a for a registered profile; the desk profiles (11 to 15) were not registered when these
figures were taken and their throughput has not been measured, and the clock-corrected receiver
some of them select costs more per frame. The parity check now includes desk profile 12.

Lifecycle (`stream_selftest`, both phones, 7 of 7): decode to the end; a one-slot event queue
with a slow consumer loses nothing; a short read every fifth read declares zero-length breaks
(with that density no frame survives, as expected) and does not fail the stream; stop then
restart decodes the file again with generation 1; repeated stop and close are harmless and
start after close is refused; a full transmit queue is reported as BUSY; transmit to a file and
receive it back gives the same payloads.

## Not done

- The acoustic smoke transfer (`scratch/garage/android_stream_smoke.py`, both directions) ran
  on 2026-12-01 on an integration branch; no repeat on `main` is recorded. The cold-start
  runs of 2026-12-02 used the library on `main` through the live link instead.
- Route change and permission denial are not exercised on a phone. Permission denial,
  short reads, read errors, a dead route, a full event queue and restart are covered with fakes
  in the JVM tests, and short reads, restart and a one-slot queue on the phones with files.
- The overrun estimate has not been observed to fire: it needs a real capture stall.
- Allocation on the capture and writer loops is argued from the code, not measured with an
  allocation tracker.
- Profile ID is a parameter everywhere, and IDs are looked up in the whole registry, so desk
  profiles 11 to 18 are accepted; the defaults are still profile 8.

# Apple PCM adapter (C3-14)

## In plain English

The C core can now encode and decode a live stream of audio: the streaming transmitter turns queued messages into samples, and the streaming receiver finds and decodes frames in samples handed to it a few milliseconds at a time. This adapter connects those two C pieces to a Mac's speakers and microphone, and, since 2026-12-02, to an iPhone's built-in microphone and speaker. The operating system's audio threads only copy samples in and out through a small C bridge; a separate worker does all the decoding and encoding. The adapter reports which devices, sample rates and channels it used, and every lost or out-of-order stretch of input, instead of quietly working around them.

It is experimental. Everything below was tested with fake audio devices on generated audio, on a Mac and on an iOS simulator, with no speaker or microphone in use, except that `cyrinx-air-send` has played one frame through a MacBook Pro's speakers (2026-12-24, profile 12: every sample was asked for and supplied, no overloads or route changes; nothing recorded the sound). Nothing here has been measured over the air, and no part of the iOS path has run on a physical iPhone: the two bench iPhones were not reachable from the Mac when it was built (see "iOS", below). Two command-line tools, `cyrinx-air-send` and `cyrinx-air-receive`, and the iOS HIL app's stream commands (docs/IOS_HIL.md) exist so that it can be.

The adapter also reports when each audio callback ran and the latencies the system claims, so the live link's guard against hearing its own transmissions can be set from a measurement rather than a fixed margin ("Playout timing", below).

## Pieces

| Piece | Where | What it does |
|---|---|---|
| `StreamTransmitter`, `StreamReceiver` | `Sources/Cyrinx/StreamPHY.swift` | Handles on `cyrinx_stream_tx_t` and `cyrinx_stream_rx_t`. Values and errors pass C codes through unchanged (`StreamStatusError.code`). No signal processing or policy. |
| Real-time bridge | `Sources/CCyrinxAudioBridge` (C, internal to the package) | The code an audio callback runs: planar input to `cyrinx_stream_rx_push`, device-time jumps to `cyrinx_stream_rx_declare_gap`, `cyrinx_stream_tx_render` to the selected output channels. Counts what it sees with C11 atomics. The Core Audio callbacks themselves are C functions here, so no Swift code runs on an audio thread. |
| `StreamAudioPump` | `Sources/Cyrinx/AppleAudio/StreamAudioPump.swift` | Portable core: the two contexts joined to the bridge. `capture` and `render` are the real-time entries; `service()` is the worker step. Usable without any audio API, for example to replay a file. |
| `StreamAudioRoute` | `Sources/Cyrinx/AppleAudio/StreamAudioRoute.swift` | Plans which device channels feed the receiver and which speakers carry the signal, and refuses what the device cannot do. |
| `StreamAudioLink` (macOS, iOS) | `Sources/Cyrinx/AppleAudio/StreamAudioLink.swift`, `StreamAudioDevice.swift` | An actor driving one device (the protocol `StreamAudioDevice`), servicing the pump every 10 ms and publishing `StreamAudioEvent`s. |
| `CoreAudioDevice` (macOS) | `CoreAudioDevice.swift` | The default input and output devices through two AUHAL units. |
| `SessionAudioDevice` | `SessionAudioDevice.swift` | A device whose audio goes through an audio session: planning, starting and stopping on it, and `AudioSessionWatch`, which turns session events into bridge notices. |
| `AudioSessionOwner` | `AudioSessionOwner.swift` | The process's one user of the audio session: which links hold a claim on it, and when it is configured, activated and deactivated. |
| `AudioSessionPolicy` | `AudioSessionPolicy.swift` | The iOS session configuration, written against a protocol (`AudioSessionControl`) so a fake session tests it, the owner and the device on a Mac. |
| `RemoteIOUnit`, `AVAudioSessionControl` (iOS) | `RemoteIOAudioDevice.swift` | The parts only iOS has: the built-in microphone and speaker through one RemoteIO unit, the real session and its notifications. |
| `StreamAudioTiming` | `StreamAudioTiming.swift` (all platforms) | The latest capture and render callback anchors and reported latencies, and the echo offset derived from them. |
| `LiveLinkAudioIO` (macOS, iOS) | `LiveLinkAudioIO.swift` | A C live link (`cyrinx_link.h`) on the same devices. |

The plan (ADR 0004) puts the adapter in its own `CyrinxAppleAudio` module. It sits in `Cyrinx` for now because the API inventory checker extracts only that module, and every new public symbol must be inventoried; the move waits for the checker.

## Threads and isolation

| Thread | Calls | Must not |
|---|---|---|
| Core Audio input callback (AUHAL; RemoteIO bus 1 on iOS) | `cyrinx_audio_bridge_input_proc`: `AudioUnitRender` into preallocated buffers, then the bridge's capture (receiver producer role) and the capture timing anchor | allocate, lock, log, decode |
| Core Audio output callback (AUHAL; RemoteIO bus 0 on iOS) | `cyrinx_audio_bridge_output_proc`: the bridge's render (transmitter render role) and the render timing anchor | allocate, lock, log, encode |
| Property listeners and session observers (any thread) | `cyrinx_audio_bridge_post_notice`: one atomic OR (iOS observers first update `AudioSessionOwner` and `AudioSessionWatch` under their locks; they are not audio threads) | anything else |
| `StreamAudioLink` actor | configuration, `service()` (receiver worker role, transmitter control role: process, drain, prepare, poll), notice handling, `send`, `cancel` | touch the audio units' buffers |

The two callbacks are the same C functions on both platforms. The timing anchors are written by the callback that owns them under a sequence counter (odd while writing); every field is a C11 atomic and a reader on another thread retries until it reads the same even counter before and after, so the writer never waits.

The Swift types are `Sendable` by isolation, not by annotation: `StreamTransmitter`, `StreamReceiver` and `StreamAudioPump` are not `Sendable` and live inside the actor (or one thread of an application's choosing); the actor is `Sendable`. The pointers that cross to the audio threads are passed through Core Audio's C refCon, outside Swift's checking, which is what the C contexts' two-role contracts allow. No `@unchecked Sendable` appears in the adapter.

Device IO is stopped (`AudioOutputUnitStop`, synchronous) before any configuration change, and the bridge is disarmed before stop, so no callback runs while the worker reconfigures or destroys a context.

## What the application must do

- Own the audio session. On macOS the link uses the system default input and output devices as they are; it never changes the default device, its sample rate, or the volume. On iOS the link configures the shared `AVAudioSession` itself (next section) and deactivates it when the caller stops or closes the link; an app that uses audio elsewhere must not reconfigure the session while the link runs. That includes the older `configureAudioSession` in `AudioScaffold.swift`, which activates the same session without a claim. Neither platform changes the volume. The terminal or app running it needs microphone permission (System Settings, Privacy and Security, Microphone) for capture.
- Choose the speakers. `SpeakerRouting` is `.left`, `.right` or `.both`; the default is `.both`, and a choice made with `setSpeakers` lasts through restarts. On 2026-11-30 one phone at the acoustic bench decoded cleanly from a Mac's right speaker alone and failed from its left speaker alone, so a caller who knows the geometry should choose. Non-selected channels get silence.
- Choose the capture layout. `CaptureLayout.automatic` (default) uses the device's preferred stereo pair, primary first, when the device has two or more input channels, otherwise its one channel; `.mono` uses one channel; `.stereo` refuses a one-channel device. The realized channels are in the route.
- Read `events`. It buffers at most `eventBufferLimit` (default 256) events and then drops the newest, counting them in `report().eventsDropped`; the worker never blocks on a slow reader. A reader that goes away is recorded as `consumerGone`; the link keeps running. `stop()` keeps messages not yet sent for the next `start()`; `close()` cancels them, each with its event if the buffer has room, and refuses new ones.
- Keep the queue fed and read outcomes. `send` returns a message handle when the C transmitter accepted it; `.transmit` events then say when its first and last samples were handed to the output and whether it completed or was cancelled. Completion means the samples went to the device, not that anyone received them.

## iOS

`RemoteIOUnit` runs one RemoteIO unit (`kAudioUnitSubType_RemoteIO`, not the voice-processing unit, which adds echo cancellation and gain control) with input on bus 1 and output on bus 0, client formats of non-interleaved Float32 at the granted rate with one buffer per hardware channel, and `MaximumFramesPerSlice` 4,096. Planning reads the session after configuring it, so on iOS `StreamAudioLink.plannedRoute`, `StreamAudioLink.probe` and `LiveLinkAudioIO.plan` activate the audio session. Microphone permission is checked when the input is described: undetermined or denied is `StreamAudioError.permissionDenied`, not silent capture.

### Session configuration

`AudioSessionPolicy.configure` makes these calls in this order and records each with its outcome in `AudioSessionReport.steps`. A required call that fails stops configuration with `StreamAudioError.audioSession(call:message:)`; a preference that fails is recorded and configuration continues, and the grant read back afterwards decides. What each costs is quoted or paraphrased from the iOS 27.2 SDK headers (`AVAudioSession.h`, `AVAudioSessionTypes.h`).

| Call | Why | Cost |
|---|---|---|
| category `.playAndRecord` (required) | the only category with simultaneous capture and playback on the built-in route | by default it plays to the receiver (earpiece); handled by the next column's option and the override below |
| mode `.measurement` (required) | "minimize the effect of system-supplied signal processing for input and/or output audio signals". The header does not promise that no gain or equalization is left; the voice modes (`.voiceChat`, `.videoChat`) instead select chat processing and Bluetooth HFP | the header: it "disables some dynamics processing on input and output resulting in a lower output playback level" |
| option `.defaultToSpeaker`, and no other | speaker instead of receiver when nothing else is connected; no `.mixWithOthers` (other apps' audio would play into the microphone), no Bluetooth options (a headset microphone), no ducking | the session is non-mixable: activating it stops other apps' audio, and a higher-priority session (a call) interrupts it |
| echo-cancelled input left off | `setPrefersEchoCancelledInput` is valid only with mode default and would process the input; the report records `isEchoCancelledInputEnabled` (iOS 18.2 and later) | none |
| `setAllowHapticsAndSystemSoundsDuringRecording(false)` | the header's default, set explicitly so system sounds do not play while capturing | system sounds are silent while the link captures |
| `setPrefersNoInterruptionsFromSystemAlerts(true)` | the header: with the "Banner" call style, ringtones and alerts do not interrupt | none; with "Full Screen" style, or once a call is accepted, the session is interrupted anyway |
| `setPreferredSampleRate(48000)` | every registered profile runs at 48 kHz | a granted rate other than 48 kHz is refused by planning (`sampleRateMismatch`); nothing resamples |
| `setPreferredIOBufferDuration(0.001)` | ask for the smallest buffer the system allows; callbacks of any length up to `MaximumFramesPerSlice` (4,096 frames) are used, and a longer capture callback is counted as an error and its frames declared missing | more callbacks per second; the grant is reported, not assumed |
| `setActive(true)` (required) | | interrupts non-mixable audio of other apps |
| `setPreferredInput(built-in microphone)` (required) | never a headset or Bluetooth microphone | |
| data source by orientation: bottom by default (`AudioSessionPreferences.microphone`: bottom, front, back, system default) | the bottom data source is the iPhone's primary microphone; the choice is the caller's | a source the device does not expose keeps the system's selection, recorded in the steps |
| polar pattern: omnidirectional by default (`polarPattern`); `CaptureLayout.stereo` asks for `.stereo` and the portrait input orientation | an omnidirectional pattern is one capsule with no beamforming; cardioid, subcardioid and stereo combine microphones | an unsupported pattern keeps the source's selection, recorded; for stereo, planning checks that two channels were granted, not that the pattern is the stereo one; one channel is refused |
| `setPreferredInputNumberOfChannels(1 or 2)` | | |
| `overrideOutputAudioPort(.speaker)`, only when the route is not the built-in speaker alone | the receiver, wired headphones or a Bluetooth output would otherwise play the signal | the header: the override lasts until the next route change; the adapter re-applies it on restart |

The grant is then read back and refused unless the category is play-and-record in measurement mode, the input is the built-in microphone and the output is the built-in speaker alone. `AudioSessionReport` holds what was granted: category, mode, options, preferred and granted sample rate and IO buffer duration, input and output latency, channel counts and maxima, the input and output ports with their channel names, data sources, supported and selected polar patterns, output volume (reported, never changed), whether other audio was playing, record permission and echo-cancelled input. `StreamAudioLink.report().session` and `LiveLinkAudioIO.sessionReport()` return it. The input device description's name carries the data source and pattern, for example `iPhone Microphone [Bottom, omnidirectional]`; with two speaker channels the output's stereo pair is (0, 1) in the order the port lists them, which `SpeakerRouting` addresses. Which physical speaker each channel is on has not been checked on a phone.

### Interruptions, route changes and media services

An app has one audio session, so all links in a process share it through `AudioSessionOwner`. Each link has its own claim:

| Claim | Meaning |
|---|---|
| unclaimed | the link uses no audio |
| acquiring | the session is being configured for it |
| held | it may run audio |
| lost | the system took the session away; active, ended with the hint to resume, or ended without it |

- The first claim configures and activates the session, and releasing the last one deactivates it.
- A second link joins the session as it is when its settings (preferences, rate, mono or stereo) are the same, without a session call. With other settings it is refused.
- Only a link that has already run on a shared session configures it again after a route change. A probe or a link that is starting never does.
- An interruption, a loss of media services or their reset voids every held claim before any link hears of it. A link that was told to wait for its caller keeps waiting, whatever happens to other links.
- An automatic restart gets a new claim only when the interruption ended with the hint to resume. A caller's `start()` always tries.

Session events become the bridge's notice bits through `AudioSessionWatch`, and `StreamAudioLink` handles them on its worker, as it does Core Audio listeners on macOS; the "Link" column below is what it does. `LiveLinkAudioIO` only hands the notices to its caller (`takeNotices()`), who decides whether to stop or start again. The HIL app's `link` command records them and does not restart. What a notice means is read from the claim when it is handled, so a late notice about an interruption that is over changes nothing:

| Notification | Claim | Notice | Link |
|---|---|---|---|
| interruption began | lost, active | interruption | stops IO, `interrupted` |
| interruption ended, should resume | lost, may resume | interruption | restarts with a declared break, `running` |
| interruption ended, no should-resume hint | lost, wait | interruption | stays `interrupted` until the caller calls `start()` |
| media services lost | lost, active; the end of an interruption does not change that | interruption | stops IO, `interrupted` |
| media services reset | lost, may resume | interruption, device lost | disposes the unit, configures the session again, new unit, `running`; or `failed` with a reason |
| route change that changes the running route (input port, data source, pattern, output ports, rate or channel counts) | held | route (rate when only the rate changed) | restarts on the re-planned route with a declared break, or `failed` with a reason; nothing if the route has been repaired since |
| route change that leaves the running route as it was | held | none | nothing |

A start compares the route with the one that was planned, sends events to the bridge, and then looks at the claim and the route once more before it starts the unit. Events before that look are seen by it, and later ones post a notice. An automatic restart that fails is tried once more on iOS, because the route may change again while IO is stopped. A restart that an interruption prevented leaves the link `interrupted`, not `failed`.

The last row matters: the adapter's own configuration and override cause route changes, and posting them would restart IO in a loop. The deprecated `AVAudioSessionInterruptionNotification` is the one observed; the iOS 27 SDK deprecates it in favour of `AVAudioSessionDidBecomeInactiveNotification` and `AVAudioSessionResumptionRecommendationNotification`, which the adapter does not observe yet. `stop()` still decodes a frame whose end was captured, and drains modem events without handling notices, so a notice pending at shutdown cannot restart IO (issue #219, item 1).

### What the iOS simulator granted

The HIL app's `session_probe` on an iOS 27.2 simulator (iPhone 17 Pro Max) on 2026-12-02: play-and-record in measurement mode with `defaultToSpeaker`, 48,000 Hz, IO buffer 0.000667 s (requested 0.001), reported input and output latency 0.0001 s each, built-in microphone with no data sources (so no data source or pattern was applied, as the steps record), built-in speaker with two channels, record permission undetermined. A simulator's audio says nothing about a phone's; these figures only show that the configuration path runs against the real `AVAudioSession`.

## Playout timing

The bridge records, for the latest armed call in each direction, the sink's sample position of the call's first frame, the host time the audio unit attached to it (`mHostTime`) and the device sample time (`cyrinx_audio_bridge_timing`, `StreamAudioPump.timing`, `StreamAudioLink.report().timing`, `LiveLinkAudioIO.timing()`). Capture positions are the receiver's or link's capture clock, declared gaps included; render positions are the transmitter's or link's render clock. With a live link attached these are the link's own clocks, the ones its self-echo gate compares (`cyrinx_link_snapshot` `captured_samples`, `rendered_samples`). The device adds the latencies the platform reports: on iOS `AVAudioSession.inputLatency`, `outputLatency` and `IOBufferDuration`; on macOS each running device's latency plus its first stream's latency, over the nominal rate (the safety offset is left out, because the callback timestamps already exclude it), and the buffer frame size.

`StreamAudioTiming.predictedEchoOffsetSamples` derives where a rendered sample is expected in the capture clock: render sample `n` at capture position `n + d`, with

    d = (C - R) + (Hr - Hc) * fs + (Lo + Li) * fs

for render anchor (R, Hr), capture anchor (C, Hc), reported output latency Lo and input latency Li. It assumes both clocks run at the nominal rate between the anchors, that the render callback's host time is when its first sample reaches the output hardware and the capture callback's host time is when its first sample left the input hardware, and it ignores the acoustic path (about 3 samples per 2 cm). It is a derivation, not a measurement. A restart forgets both anchors, so there is no offset until both directions have run again; the sample positions carry on.

How the live link's gate could use it (the gate in `cyrinx_link.c` is unchanged): today it treats a received frame as its own when its capture range overlaps a transmission's render range widened by `self_gate_margin_samples` (9,600) on each side, which assumes d is near 0. With d known, the remembered ranges would be shifted by d and the margin reduced to the uncertainty of d. The measurement that would set it: with the gate disabled, decode the link's own frames and compare each frame's capture start with its render start; the spread of those differences, against `predictedEchoOffsetSamples` taken at the same time, says whether the reported figures can be trusted. No such measurement has been made on any device.

## Rates and resampling

Every registered profile runs at 48 kHz, and 48 kHz native is the only qualified path. Planning refuses a configuration at another rate, even on a device that runs at it, and an input device at another rate (`sampleRateMismatch`). Input resampling is not implemented. For output, `allowOutputResampling` lets the AUHAL unit convert 48 kHz to the device rate; the route then reports `outputResampledTo` and its summary says `resampling=output 48000->R by Core Audio`. No resampler is used silently.

## What is recorded

`StreamAudioLink.report()` returns the timing anchors and reported latencies (above), on iOS the session report, the lifecycle (idle, running, interrupted, stopped, failed with a reason, closed; the last 64 transitions), the route (device names, UIDs, transport, nominal rates, channel counts, preferred stereo pairs, capture channels, speaker channels, resampling), counts of route, rate, overload, interruption and device-loss notices, the C receiver and transmitter snapshots, and the bridge counters:

- capture: callbacks, frames, largest callback, ingress-full calls, device-time jumps and their frames, backward steps, requested breaks, frames delivered while disarmed, unreadable calls (missing channel or `AudioUnitRender` error), clipped samples per receiver channel (|x| >= 1), non-finite samples, and stereo callbacks whose two channels were bit-identical (a duplicated, not a second, microphone);
- render: callbacks, frames, largest callback, frames rendered as silence while disarmed, transmitter errors, samples beyond full scale.

## Discontinuities

The bridge tracks the device time of each input callback. A forward jump is declared to the receiver as that many missing frames, unless the input device changed, when the two clocks cannot be compared and only a break is declared; a backward step or overlap is a zero-length break; frames delivered while the bridge is disarmed are declared when it is re-armed. The receiver turns each into a GAP event with an exact range and never delivers a frame spanning it. A route change, rate change, device loss or interruption end restarts IO on the newly planned route with a requested break; a route the existing receiver cannot use (another rate, fewer channels than it was built for) stops the link with `failed` and a reason rather than adapting.

## Tests

Two Swift Testing suites, digital and hardware-free:

- `StreamAudioAdapterTests`: a generated mono or stereo capture fed through the bridge in seeded irregular buffer sizes yields frame for frame the batch decoder's payload, validity, receiver and reason; rendered output in irregular sizes equals the batch reference bit for bit on the routed channel(s) and is silent elsewhere, for left, right and both; exact gap ranges for device-time jumps, backward steps, disarmed spans and requested breaks; ingress overflow reported as contiguous exact gaps; clipping, non-finite, duplicated-channel and missing-channel counting; route planning refusals; mid-frame cancellation with the exact rendered range; and zero allocator calls on the calling thread for capture and render with both contexts attached (with a negative control).
- `StreamAudioLinkTests`, with a fake device: capture and render on two threads concurrent with the worker match the batch references; stop and restart declares the stopped interval exactly; a compatible route change restarts and reports the new route, an incompatible one fails with a reason; interruption stops and resumes; layout refusals; a departed consumer and a full event buffer are recorded without blocking.

- `AudioSessionPolicyTests`, with a fake session shaped like an iPhone's (three data sources, the receiver as play-and-record's default output, a two-channel speaker): the call order (category before activation, activation before input selection); the default choice of the bottom data source and the omnidirectional pattern over a front cardioid selection; the report carries granted, not requested, values; the receiver overridden to the speaker, and refusal when the override does not take or headphones keep the route; refusal of a session not granted measurement mode, a failed category or activation, and no built-in microphone; a failed sample-rate preference recorded and the granted 44.1 kHz refused by planning; data-source and pattern fallbacks recorded; stereo capture asking for the stereo pattern, and refused by planning when the source has none.
- `AudioSessionWatchTests`: which events post which notices; route changes post only when the running route changed (rate only: the rate notice); nothing before a link attaches or after it detaches.
- `SessionSharingTests`, `SessionInterruptionTests` and `SessionStartTests`, with links on one fake session: refused, joining, probing and failing links leave a running one alone; every order of an interruption's end, its notice and the caller's `start()`; each kind of event injected at every step of a start and of a restart, with the link afterwards either running on the active session and the microphone it reports, or running nothing.
- `StreamAudioTimingTests`: anchors follow the sink clocks (a device-time jump and a disarmed span move the capture position by exactly their frames; disarmed calls record nothing); the echo-offset formula; and 20,000 anchor writes on one thread against continuous reads on another, every read satisfying the invariant the writer maintains (no torn read), with reads seen while the writer ran.
- `AppleAudioCallbackTests`: the C callbacks both platforms install, called with a timestamp on an output unit that is created but never initialized (HAL output on macOS, RemoteIO on iOS; no audio IO): the output callback makes no allocator call, renders to the routed channel and records the render anchor; the input callback, whose `AudioUnitRender` fails on that unit, counts a device error, declares its frames missing and records the capture anchor. On macOS its window also makes no allocator call; on the iOS 27.2 simulator that window was measured to allocate inside the failing `AudioUnitRender` (an error path a running unit does not take), so it is not asserted there.
- `StreamAudioLinkTests` gained: an interruption ending without the should-resume hint waits for the caller's `start()`; a route notice pending at `close()` does not restart IO (this test fails with the previous `stop()`), and the session is relinquished on stop, not on internal restarts; the report carries timing; notices that arrive together restart IO once; a failed service pass gives the session back and the link can start again; a configuration at another rate is refused; timing is never paired across a restart; a failed restart on macOS is tried once.

`./scripts/test-sanitizers.sh` runs all of them under AddressSanitizer and ThreadSanitizer. On the iOS 27.2 simulator (`xcodebuild test-without-building -scheme cyrinx-Package` with `-only-testing` for `AudioSessionPolicyTests`, `AudioSessionWatchTests`, `SessionSharingTests`, `SessionInterruptionTests`, `SessionStartTests`, `StreamAudioTimingTests`, `AppleAudioCallbackTests`, `StreamAudioLinkTests` and `StreamAudioAdapterTests`) the 74 tests of those nine suites pass (2026-12-24, on e01fae0). The whole package, test target included, builds for the iOS simulator (`xcodebuild build-for-testing -scheme cyrinx-Package`); `Examples/AndroidHIL`'s live mode is macOS-only so that it does (issue #218).

## Command-line tools

```sh
# Device discovery and a render to a file; plays nothing.
swift run cyrinx-air-send --profile 12 --speakers both --bytes 1000 --frames 3 --dry-run /tmp/air-send.wav
# Decode a file through the same bridge; records nothing.
swift run cyrinx-air-receive --profile 12 --out /tmp/air-rx --dry-run /tmp/air-send.wav

# Acoustic bench only: these play and record.
swift run -c release cyrinx-air-send --profile 8 --speakers right --bytes 27392 --frames 5
swift run -c release cyrinx-air-receive --profile 8 --seconds 60 --out /tmp/air-rx-live
```

Both print the profile, the realized devices, rates, channel layouts and resampling, refuse a device not at the profile rate (exit 2), and print one line per frame. `cyrinx-air-send` prints each frame's SHA-256 over the whole zero-filled frame payload; `cyrinx-air-receive` writes `frame-NNNNNN.bin` (payload), `.mask` (one `1`/`0` per block) and `summary.txt`, prints the same SHA-256, and exits 1 when no frame decoded a valid block. It refuses a directory that already holds a run, and exits 1 as soon as the link fails, keeping what it had received. A dry-run file is stereo, left then right, whatever channels the Mac's own output uses. Without `--profile`, send uses profile 12 and receive profile 14 when the registry has them, otherwise profile 8, and says which.

## Not done

- Session handling not covered: an app's own notification observer that calls `probe` or `plan` from inside a session call Cyrinx is making would wait forever; a duplicated "interruption began" would be taken for a new one; whether two RemoteIO units can capture at once is not known; errors from deactivating the session are ignored.
- Any over-the-air run: `cyrinx-air-send` has played one frame through a Mac's speakers with nothing listening, and `cyrinx-air-receive` has only discovered devices and read files.
- Any run of the iOS path on a physical iPhone: no granted parameters, latencies, data sources or speaker channel order have been read from a phone, no frame has been played or recorded through it, and RemoteIO start, interruption, route-change and media-services handling have run only against fakes. On 2026-12-02 neither bench iPhone (D15P, D17P) enumerated on USB; `xcrun devicectl` listed both as `unavailable` and refused with CoreDeviceError 4016 ("The device is not able to fulfill the requested usage assertion requirements"). docs/IOS_HIL.md lists what to run once one is reachable.
- The iOS 27 replacements for the interruption notification (above), and permission requested by the adapter itself (the HIL app requests it at launch).
- Any measurement of the echo offset (`predictedEchoOffsetSamples`) against frames heard on a device.
- Input resampling, and measured latency, CPU, dropout and thermal traces on a device (C3-16).
- Permission denial is not modelled or tested. The expectation, not verified here, is that a denied microphone on macOS delivers silence rather than an error, which the adapter could not tell from a quiet room.
- A batch-decoder behavior the adapter exposes: with two input channels whose primary is silent and secondary carries the frame, `cyrinx_batch_decode_v2` (and so the streaming receiver) selects the primary and recovers no block, measured in a digital loopback of profile 8. A stereo capture with one dead microphone therefore decodes nothing unless captured as mono from the live channel. The same applies to dry runs: a file written with `--speakers right` has a silent left channel, and `cyrinx-air-receive --dry-run` on it decodes no block (measured 2026-12-01: three frames found, 0/107 blocks each); with `--speakers both` all three frames decode 107/107 and their SHA-256 values equal the sender's.

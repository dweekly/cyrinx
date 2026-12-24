# iOS HIL: Bulk PHY parity + iPhone 17 Pro Max OTA results

Sections 1 to 5 are fresh as of 2026-06-10; section 6 (the C streaming path) as of
2026-12-02. Status: audible-band bulk PHY brought to parity with
the Android HIL app and measured over the air on an iPhone 17 Pro Max
(iPhone18,2) tethered to a MacBook Pro M4. Companion to
[ACOUSTIC_BULK_PHY.md](ACOUSTIC_BULK_PHY.md) (Pixel 7a results) and
[ULTRASONIC_BAND.md](ULTRASONIC_BAND.md) (inaudible-band findings).

Code: `Apps/HIL/iOS/App/{BulkDemod,IOSAudio,HILAutomation}.swift`,
`Apps/HIL/iOS/App/CyrinxHILiOSApp.swift`; harness
`scratch/hw20k/{ios_harness,ios_ota_test,ios_phase_coherence}.py`;
validator `scratch/hw20k/validate_swift_decode.swift`.

## 1. Headline measured results

Physical setup: iPhone 17 Pro Max face-up on a soft cloth on the MacBook Pro
left palm rest (same geometry as the Pixel 7a runs); both devices at maximum
volume; normal office ambient. 48 kHz PCM16, NFFT 2048, CP 768, 16-QAM rate
3/4, 5 frames per direction (21.0 s span each).

| Direction | Band | Decoder | Frame-attributed blocks verified | Goodput |
|---|---|---|---|---|
| Mac → iPhone | 1.1–23 kHz | **on the iPhone** (BulkDemod.swift) | 375/375 (96,000 B) | **36.57 kbps** |
| iPhone → Mac | 0.6–11 kHz | on the Mac (modem.py) | 173/175 (44,288 B) | **16.87 kbps** |

Goodput uses frame-attributed position verification: each counted block is
CRC32-valid **and** byte-identical to the transmitted DetRng PRBS at the same
position within the uniquely attributed frame (block j == payload position j),
divided by the span
from the first frame's chirp to the last frame's final data sample. Preambles,
sync symbols, pilots, FEC, CRCs, and inter-frame gaps all count against it.
The historical campaign did not additionally bind that attributed frame to a
scheduled-stream slot, so it is not silently relabeled as the later Cyrinx 2.0
strict scheduled-slot contract.

The Mac→iPhone number matches the Pixel 7a (36.571 kbps) almost exactly — the
iPhone mic + Mac left speaker in this geometry behave equivalently. The
iPhone→Mac number is lower than the Pixel's 27.3 kbps because the iPhone
speaker is band-limited (see §4): its usable coherent band is roughly half as
wide (≈11 kHz vs ≈17 kHz).

Reproduce:
```
.venv/bin/python3 scratch/hw20k/ios_ota_test.py m2i   # on-device decode
.venv/bin/python3 scratch/hw20k/ios_ota_test.py i2m   # Mac-side decode
```

## 2. Device-control mechanism (the iOS analog of `adb am`)

iOS has no `adb am`, so the app is driven over USB with **devicectl + process
environment variables**:

1. The Mac harness launches the app with a JSON env dictionary:
   `xcrun devicectl device process launch --terminate-existing
   --environment-variables '{"CYRINX_CMD":"rec_pcm", ...}' <bundle-id>`.
2. On launch the app reads `CYRINX_*` from `ProcessInfo.environment`
   (`HILAutomation.runIfRequested`), runs exactly one primitive on a background
   queue, and writes the capture PCM + a `result.json` summary into its
   Documents container.
3. The harness pushes/pulls files with
   `xcrun devicectl device copy {to,from} --domain-type appDataContainer
   --domain-identifier <bundle-id> --source Documents/<name>`. File sharing is
   enabled via `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`.
4. The harness polls `result.json` for `ok:true` and the expected `done` log
   line, then pulls the PCM.

Primitives (`CYRINX_CMD`): `rec_pcm`, `play_pcm`, `bulk_decode`, `noop`, and
the stream and link commands of section 6. See the header of
`HILAutomation.swift` for the full env-key contract.

Console logs are *also* emitted via `NSLog`/`print`, but the `result.json` +
embedded `log` array is the reliable scriptable channel; we do not depend on
`devicectl device console`.

### Gotchas discovered
- **The iPhone must be awake/unlocked.** `devicectl process launch` is denied
  with `FBSOpenApplicationServiceErrorDomain error 1 / Locked` on a locked
  device, and iOS silences mic capture / throttles audio render when the app is
  not foreground — the analog of Android's top-visibility mic-silencing. The
  app sets `isIdleTimerDisabled = true` and shows a foreground status view
  during automation; the operator must keep the screen unlocked.
- **`devicectl` has no file-delete.** To avoid reading a stale `result.json`,
  the harness overwrites it with a `{"ok":false,"stale":true}` placeholder
  (`ios_clear_result`) before each command.
- Capture uses `AVAudioSession` category `.playAndRecord`, **mode
  `.measurement`** (disables AGC/EQ/processing — the iOS analog of Android
  `UNPROCESSED`; AGC/NS would wreck QAM). Measured hardware input rate is
  **48 kHz** on this device; the tap output is converted to the requested
  rate/channels via `AVAudioConverter`. Playback uses `.playback` +
  `overrideOutputAudioPort(.speaker)`.

## 3. Swift decoder is bit-compatible with the Python reference

`BulkDemod.swift` is a faithful port of the modem.py RX path (and its Kotlin
sibling), validated before trusting any OTA number — exactly how the Kotlin
port was validated. On an **identical** digital-loopback capture
(`/tmp/ref_capture.pcm`, generated by modem.py, mild AWGN):

| Decoder | blocks verified | EVM |
|---|---|---|
| Python `modem.demodulate_frame` | 75/75 ordered | 0.0223 |
| Swift `BulkDemod.decodeCapture` | 75/75 ordered | 0.0223 |

Identical to 4 decimal places, confirming the FFT (numpy-irfft conventions),
splitmix64 `DetRng`, Gray 16-QAM max-log LLR, frame-wide deinterleave,
depuncture, K=7 (171,133) Viterbi traceback, and CRC32 all match. Reproduce:
```
.venv/bin/python3 scratch/hw20k/validate_swift_decode.swift   # see header for swiftc cmd
```
(The validator links `BulkDemod.swift` directly — it is pure Foundation, no
UIKit/AVFoundation — so the exact source the app ships is what gets checked.)

Note: the Swift port uses **within-frame positional** verification (block j ==
payload position j of the attributed frame), tightening the looser
set-membership check in the original Kotlin port. It still does not establish
the later referee's scheduled-stream slot identity.

## 4. iPhone speaker is the binding constraint (audible roll-off + ultrasonic incoherence)

The iPhone 17 Pro Max **microphone** is excellent (Mac→iPhone hits the same
36.6 kbps as the Pixel). The **speaker** is the bottleneck in both bands.

**Audible roll-off.** Spectral probe of an iPhone→Mac capture (data region,
0.6–17 kHz drive):

| Band | rx level |
|---|---|
| 0.6–2 kHz | +2.3 dB |
| 2–6 kHz | +5.5 dB |
| 6–10 kHz | −2.7 dB |
| 10–14 kHz | −18.4 dB |
| 14–17 kHz | −33.3 dB |

Driving the full 0.6–17 kHz band (the Pixel's profile) collapses the link
(EVM 0.3–0.9, ~32% of blocks). Confining to **0.6–11 kHz** — where the
transducer radiates coherently — gives EVM ~0.1 and 173/175 blocks. This is a
transducer limit, not a code bug.

**Ultrasonic phase incoherence (decisive measurement, mirrors
ULTRASONIC_BAND.md).** Single-tone, 2 s, iPhone speaker → Mac mic, 96 kHz,
STFT phase of the fundamental detrended, std reported:

| Tone | Drive amp | Phase-jitter std | rx_rms | Interpretation |
|---|---|---|---|---|
| 8 kHz | 0.9 | 0.006 rad | 0.065 | clean, coherent |
| 19.5 kHz | 0.9 | 9.9 rad | 0.009 | INCOHERENT |
| 19.5 kHz | 0.4 | 11.5 rad | 0.009 | INCOHERENT |
| 22 kHz | 0.9 | 31.4 rad | 0.010 | INCOHERENT |
| 22 kHz | 0.4 | 25.5 rad | 0.009 | INCOHERENT |

The iPhone 17 Pro Max speaker radiates ultrasonic *power* (~7× weaker than at
8 kHz) but with scrambled phase — even more uniformly incoherent than the
Pixel 7a (which was intermittent at 19.5 kHz). So, like the Pixel, an
inaudible (≥18 kHz) **uplink from the iPhone** cannot carry coherent OFDM/QAM;
it would need a non-coherent (energy/MFSK/OOK) modulation at much lower rate.
The Mac→iPhone inaudible *downlink* should work (MacBook tweeter is coherent to
24 kHz, iPhone mic captures it), but was not separately re-measured here; the
audible Mac→iPhone link already exercises bins to 23 kHz at EVM ~0.11.

Reproduce: `.venv/bin/python3 scratch/hw20k/ios_phase_coherence.py`

## 6. The C streaming path on the iPhone (stream and link commands)

### In plain English

The app can now run the project's C modem itself on the iPhone, through the
Apple audio adapter's iOS path (docs/APPLE_AUDIO.md, "iOS"): it can play
generated frames, decode the microphone, decode a file, and run the live link
that discovers a peer and exchanges a message. It is driven exactly like the
commands above. None of it has run on a physical iPhone yet: when it was built
(2026-12-02) neither bench iPhone was reachable from the Mac. What has run is
the no-sound commands on an iOS simulator.

### Commands

In `Apps/HIL/iOS/App/StreamCommands.swift` and `LinkCommands.swift`; outputs go
to Documents under `CYRINX_OUT` (letters, digits, dot, underscore, hyphen; no
leading dot), plus `result.json` with `ok`, the summary fields and the log.

| `CYRINX_CMD` | Does | Sound |
|---|---|---|
| `session_probe` | configures the audio session and reports what it granted (route, rate, IO buffer, latencies, data source, pattern, speaker channels, every configuration step); without record permission, probes the output only and says so | none (activates the session) |
| `stream_tx` | `CYRINX_FRAMES` generated payloads (`CYRINX_SEED`, `CYRINX_PAYLOAD_BYTES`, `CYRINX_PROFILE`, default 8) to `CYRINX_SINK=speaker` through `StreamAudioLink`, or `=file` through the pump into `OUT.f32` | speaker: plays |
| `stream_rx` | decodes the microphone for `CYRINX_SECONDS`; per frame a log line with the block mask and payload SHA-256, `OUT.frame-NNNN.bin` | records |
| `stream_file` | decodes `CYRINX_IN` (float32, `CYRINX_CH` channels) through the same bridge and receiver | none |
| `link` | one live link on the built-in microphone and speaker for `CYRINX_SECONDS`, sending `CYRINX_SEND_TEXT` or `CYRINX_SEND_SIZE` generated bytes (the LCG of the Android app's `LinkCommands.generatedMessage`); `CYRINX_TX_PROFILE` 14, `CYRINX_RX_PROFILE` 12 by default (the phone's side of `cyrinx-air-link`'s defaults) | plays and records |
| `link_selftest` | two links in the app joined by a simulated channel, as `cyrinx-air-link --dry-run` | none |

Session choices for every audio command: `CYRINX_MIC` (bottom, front, back,
systemDefault), `CYRINX_PATTERN` (omnidirectional, cardioid, subcardioid,
stereo, systemDefault), `CYRINX_CAPTURE` (automatic, mono, stereo),
`CYRINX_SPEAKERS` (both, left, right). Summaries carry the session report, the
bridge counters and the timing anchors with `predicted_echo_offset_samples`
(docs/APPLE_AUDIO.md, "Playout timing"). Payloads come from the generator the
Android app and `scripts/android_stream.py` share, so the host checks bytes by
hash.

### Who can send a command

The stream and link commands record the microphone and play sound, so they
exist only in Debug builds; a Release build answers `refused` (checked on the
simulator). Their only input is the process environment given at launch. On
iOS only a host the phone is paired with and trusts, with Developer Mode on,
can launch an app with an environment (`xcrun devicectl device process launch
--environment-variables`); the app declares no URL scheme, document type or
other entry through which another app on the phone could send a command. This
is narrower than the Android app's exported activity (issue #183), which any
app on the phone can send an intent to. Files are confined to Documents.

### Host script

`scratch/hw20k/ios_stream.py` drives the commands on a phone (`--device D17P`,
devicectl) or a simulator (`--simulator UDID`, simctl) and writes each run under
`artifacts/ios-stream/` (not tracked):

```sh
# No sound.
.venv/bin/python scratch/hw20k/ios_stream.py --device D17P probe
.venv/bin/python scratch/hw20k/ios_stream.py --simulator UDID roundtrip   # stream_tx to a file, stream_file back
.venv/bin/python scratch/hw20k/ios_stream.py --simulator UDID selftest
# Acoustic bench only: takes the bench audio lock (harness.py), plays and records.
swift build -c release   # the air tools ios_stream.py calls
.venv/bin/python scratch/hw20k/ios_stream.py --device D17P pair --direction m2i --profile 8 --speakers right
.venv/bin/python scratch/hw20k/ios_stream.py --device D17P pair --direction i2m --profile 8
.venv/bin/python scratch/hw20k/ios_stream.py --device D17P link --seconds 240
```

`pair` sends one frame each way between the Mac's air tools and the phone and
passes when the receiver's payload SHA-256 equals the sender's.

### What has run

On an iOS 27.2 simulator (iPhone 17 Pro Max), Debug build, 2026-12-02, no
sound: `roundtrip` (three profile 8 frames rendered by `stream_tx` to a file,
decoded by `stream_file` at 107/107 blocks each, SHA-256 equal to the host's
generator); `selftest` (2,000 generated bytes one way and a short text the
other, both `receipt-confirmed`, 77.7 s of simulated audio in 13.3 s);
`session_probe` (granted values in docs/APPLE_AUDIO.md, "What the iOS simulator
granted"); a Release build refusing `stream_tx`. A signed Debug build for a
device (`generic/platform=iOS`, team V83C69HYSQ, automatic signing) builds.

Repeated on 2026-12-24 on 738edeb (after merging `main` at b3c9e3a and giving the
audio session one owner), same simulator model and iOS version, simulator audio routed to
a silent virtual device: `roundtrip` passed with the same three-way SHA-256
agreement; `selftest` passed (77.7 s simulated in 10.7 s); `session_probe`
granted the same category, mode, rate and IO buffer.

Not run: anything on a physical iPhone. On 2026-12-02 neither D15P (iPhone 15
Pro Max, iOS 26.7.2) nor D17P (iPhone 17 Pro Max, iOS 27.2.1) enumerated on the
Mac's USB bus (`ioreg` listed the two Android phones and no iPhone); `xcrun
devicectl list devices` showed both `unavailable` (paired, Developer Mode
enabled, last connected 2026-11-13 and 2026-10-23), and every devicectl command
failed with `The device is not able to fulfill the requested usage assertion
requirements. (com.apple.dt.CoreDeviceError error 4016 (0xFB0))`.

To run it on a phone, a person must: connect the iPhone to the Mac by a data
cable (it must appear in `xcrun devicectl list devices` as `available`), unlock
it and keep it unlocked with the app in the foreground, accept "Trust This
Computer" if asked, and tap Allow on the microphone prompt the first time the
app opens. Then, from the repository:

```sh
xcodebuild -project Apps/HIL/CyrinxHIL.xcodeproj -scheme CyrinxHILiOS -configuration Debug \
    -destination 'platform=iOS,name=D17P' -derivedDataPath /tmp/cyrinx-ios-dev -allowProvisioningUpdates build
xcrun devicectl device install app --device D17P /tmp/cyrinx-ios-dev/Build/Products/Debug-iphoneos/CyrinxHILiOS.app
.venv/bin/python scratch/hw20k/ios_stream.py --device D17P probe
```

## 7. Status and limitations

Measured experiment, one device pair, one geometry. The bulk PHY of sections 1
to 4 (`BulkDemod.swift`) is not integrated into the public Swift/C transport
API; it decodes on the device in batch; MCS is open-loop. The C streaming path
of section 6 is the integrated one, and has not run on a phone. The iPhone→Mac band was tuned by
hand to the transducer (0.6–11 kHz); a closed-loop per-bin SNR survey would set
it automatically. The optional inaudible Mac→iPhone downlink was not separately
measured.

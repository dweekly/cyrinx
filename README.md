# cyrinx

**Send data between devices with sound.** [cyrinx.org](https://cyrinx.org) ·
[latest release, 3.0.0-beta.1](https://github.com/dweekly/cyrinx/releases/tag/v3.0.0-beta.1), a test version
([2.0.0](https://github.com/dweekly/cyrinx/releases/tag/v2.0.0) is the last stable one) ·
[glossary](docs/GLOSSARY.md)

Cyrinx lets a laptop and a phone pass data to each other using the speakers and microphones they
already have. The data itself needs no Wi-Fi, Bluetooth or cable. One device plays a burst of audible
sound that carries the data. The other records it, repairs the damage done by echoes and noise, and
checks each 256-byte block before accepting it.

It is **research software** for close range, written in C with Swift and Kotlin around it. It is not a
finished file-transfer product.

## What works today

| Situation | What was measured | Where the code is |
|---|---|---|
| Phone resting on the laptop, one way | **65.9 kbps** (about 8 kilobytes a second) from a MacBook Pro to a Pixel 7a, with 98.5% of blocks recovered. The phone recorded; the laptop decoded afterwards. This is a benchmark, not what to expect across a desk. | In every release since 2.0 |
| Devices roughly 20 to 65 cm apart on a desk (estimated by sound), both ways | Two idle devices found each other and swapped a short text with receipts within 90 seconds in **23 of 30 attempts** (a Mac, a Pixel 7a and a Moto G, in pairs). A repeat series stopped early, after 3 passes and one attempt that was cut off. Half the receipts took longer than about 70 seconds. The two phones needed one setting changed by hand; with that fixed they passed 7 of 8 on 2026-12-24. Each device decoded for itself. Those attempts used long control sounds. **With the short ones that are now the default, texts take seconds:** see below. | In the test version 3.0.0-beta.1, experimental |

**How long does a message take?** Between two phones lying still in one garage, both at full volume, all 176 messages of a
trial on 2026-12-25 were [confirmed, and none was sent twice](docs/research/garage-quick-turns-2026-12-25.md). On a
free channel a 40-byte text took about 3 seconds from sending to confirmed, 700 bytes 4 to 5 seconds and 5,000 bytes
about 12. In separate runs, a text each way was confirmed about 10.5 seconds after the second app started (median
of 6 starts). When both phones sent at once it took longer.
The phones ran the live link, the layer below `SoundMessenger`. The library itself then ran with real sound for the first
time: [in all 14 runs](docs/research/message-library-garage-2026-12-25.md) between the same phones, every message
arrived once and was confirmed. 5,000 bytes took 8 seconds from one phone and 13 to 27 from the other. No Mac has exchanged messages with the short control
sound yet. Update both devices together: one that uses the old default, a longer control sound, cannot connect to one
that uses the new.
The [sample chat app](Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25) also sent a text, a contact card and a
picture between those phones, in several trials that day. All were confirmed. With the newest code a picture of about 5 kilobytes
took 7 seconds in 8 of 8 runs, against 13 to 15 in an earlier trial. One of 21 kilobytes took 18 instead of 43.
In a simulation without echo or noise, once connected, the sender had the receipt for 10,000 bytes after 5.9
seconds from a Mac to a phone and 6.4 the other way.
[How long a message takes](docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes) has all the figures.

**Why so much slower than the benchmark?** The benchmark was one way. Messages need answers, so the
devices take turns. The desk formats also have long guard times for echoes and carry less in each sound.

**Not shown yet:** any second room for the desk results, any moving device, an iPhone on the newer
two-way link, or two Macs together. The older formats tried
between devices on that desk (profiles 1 and 2, and a scrambled version of 2) recovered nothing; the
desk results use newer ones with longer gaps for echoes.

More detail: [the touching-distance results and how strong they are](docs/RESULTS.md) ·
[every attempt of the December 2 study, failures included](docs/research/cold-start-matrix-2026-12-02.md) ·
[what failed and why](docs/NEGATIVE_FINDINGS.md).

### Evidence availability and claim boundary

For the 65.9 kbps result the repository keeps the block counts, and fingerprints of the experiment
plan, the run manifest and the decoder. The recordings and the full manifest are not in it. Anyone
can check the arithmetic; nobody outside the project can repeat the decoding. That setting also
missed the project's own reliability target, because it lost more blocks than the slower one tested
beside it. [docs/RESULTS.md](docs/RESULTS.md) has the full accounting, and the [2.0.0 release
notes](docs/releases/v2.0.0.md#scope-and-limitations) list the limits.

A new claim to be faster than something else needs recordings, decoder and a replay command that
anyone can run.

## What it could be used for, and what to use instead

These are ideas, except the last. Nobody has shown the others working with Cyrinx. The ranks are our judgment, from two
tests of our own: Cyrinx and five other packages in the same 24 **simulated** rooms, and Cyrinx, ggwave and aicodix modem
in **real sound** between two still phones in one garage. Cyrinx's largest message there, 5,376 bytes in one sound,
arrived whole in only 14 of 32 tries. The packages met different passages of speech and music there, and the recordings
were compressed on a computer, not by a phone's own recorder.
[COMPARISON.md](docs/COMPARISON.md) gives the reasons, the numbers and what the test cannot show.

| Use | First choice | Where Cyrinx stands |
|---|---|---|
| Put a scene, date or place inside every recording in a room | [ggwave](https://github.com/ggerganov/ggwave) when you cannot choose the compression; provisionally Cyrinx for short labels when the recording is kept at 64 kbit/s or better | Third in the first case, behind [aicodix modem](https://github.com/aicodix/modem): not readable after a 16 kbit/s speech setting. In the second, 16 bytes took 0.64 s of sound and ggwave's 1.83, and in one garage it was read more often under speech or music |
| Send a code through each microphone to label a mixing desk | ggwave or Cyrinx | Shared first. Shorter sounds, but ggwave has more examples to start from |
| Teach a class networking that it can hear | Cyrinx | Connecting, taking turns and receipts are built in |
| Keep a synthesizer's settings inside a recording | Cyrinx, provisionally | Up to about 2,800 bytes in a recording kept at 128 kbit/s. Larger ones did worse, and none survived MP3 at 64 |
| Send text through an old lift's intercom or a walkie-talkie | None tested. [Rattlegram](https://github.com/aicodix/rattlegram) and aicodix modem are designed for narrow voice channels | Not suitable. Do not rely on any of these in an emergency |
| Swap messages and small pictures between two devices | Cyrinx | First. Measured between two phones in a garage |

For sound that people should not hear, for a web page, or for a small chip, use ggwave. Cyrinx has no
version for browsers or small chips, and its messaging is audible.

## Choose where to start

| You want to | Start with |
|---|---|
| Send messages between devices from your own app | [ADD_TO_YOUR_APP.md](docs/ADD_TO_YOUR_APP.md), step by step, then [MESSAGING.md](docs/MESSAGING.md) for the whole library |
| Encode and decode bytes in a Swift app | [Using the library](#using-the-library-swiftpm), then [BATCH_PHY.md](docs/BATCH_PHY.md) |
| Use the codec from C | [`cyrinx_batch.h`](Sources/CCyrinx/include/cyrinx/cyrinx_batch.h) in the test version, or [`cyrinx_bulk.h`](Sources/CCyrinx/include/cyrinx/cyrinx_bulk.h) in 2.0. The C interface can still change: [what is kept](docs/API_INVENTORY.md), [the rules](docs/adr/0001-canonical-ownership-and-versioning.md) |
| Try two devices talking to each other | [LIVE_LINK.md](docs/LIVE_LINK.md) and its silent `--dry-run` |
| See a sample app | [The chat sample](Apps/Chat/README.md) for Mac, iOS (tried in Apple's simulator only) and Android |
| Try the Android chat app without building it | [How to install the test build](Apps/Chat/LIVE.md#running-it). The download needs a GitHub sign-in. The app has a silent demo. To chat by sound, the other device can be a second Android phone with a build of the same age, or a Mac running this repository's chat app. An experiment: the test build itself has only been tried on an emulator without sound |
| Understand how the signal works | [ACOUSTIC_BULK_PHY.md](docs/ACOUSTIC_BULK_PHY.md) and the [glossary](docs/GLOSSARY.md) |
| Repeat a measurement | [BENCH.md](docs/BENCH.md) |
| Change the code | [CONTRIBUTING.md](CONTRIBUTING.md) |
| Know what comes next | [ROADMAP.md](ROADMAP.md) and the [3.0 plan](docs/CYRINX_3_PLAN.md) |

## Using the library (SwiftPM)

```swift
// Package.swift
.package(url: "https://github.com/dweekly/cyrinx.git", from: "2.0.0")
// target dependency: .product(name: "Cyrinx", package: "cyrinx")
```

```swift
import Cyrinx
import Foundation

let phy = BulkPHY()                        // the measured wideband bulk PHY
let g = phy.geometry()!                    // frame geometry for the config
let payload = Data(repeating: 0xA5, count: g.payloadBytes)
let wave = phy.encode(payload)!            // Float samples at 48 kHz
let decoded = phy.decode(wave)!            // or decode(_:combining:) for two-mic MRC
assert(decoded.isComplete && decoded.payload == payload)
```

This round trip needs no audio hardware: it encodes one frame and decodes the samples directly. To use
real sound, your app must play and record at 48 kHz, split and retry messages, and choose a volume.
Two things that catch people out:

- `encode` takes exactly one frame of data (`payloadBytes`). Fill spare room with varied bytes. A frame
  that is mostly zeros can lose some or all of its blocks, for a reason explained in
  [BATCH_PHY.md](docs/BATCH_PHY.md#payload-size-and-content).
- `BulkPHY()` uses a conservative setting meant for touching distance. It is not the 65.9 kbps
  setting, and it recovered nothing across a desk.

New in the test version, all experimental. Its interfaces and sounds can still change, so name it with
`exact:` if you build on these:

- [`BatchPHY`](docs/BATCH_PHY.md): the same job with named settings, called profiles, including eight
  for devices apart on a desk.
- [Streaming on a Mac](docs/APPLE_AUDIO.md) and [on Android](docs/ANDROID_AUDIO.md): sending and
  listening continuously. Android runs the same C code as the Mac. (The Android test app also keeps an
  older Kotlin decoder, `BulkDemod.kt`, for one fixed format;
  [which one is used where](Apps/HIL/android/README.md).)
- [`SoundMessenger`](docs/MESSAGING.md): a small library for apps, in Swift and Kotlin, that finds a device,
  connects and sends messages. Tried with real sound between two Android phones, and in simulation.
- [The live link](docs/LIVE_LINK.md): the C code below it, which does the finding, the turns and the receipts.

Messages are **not encrypted or authenticated**. The optional encryption code is experimental and
unaudited; see [SECURITY.md](SECURITY.md).

## Build, test and try it

Needs macOS with a Swift 6 toolchain. The C code also builds on Linux and Android.

```bash
swift build
swift test                                   # no audio hardware needed
swift run cyrinx-example-loopback            # two in-memory endpoints
swift run cyrinx-example-adaptive-bulk       # encode and decode in memory
swift run cyrinx-air-link --dry-run --send-text "hello"   # two devices, simulated
```

None of those makes a sound. [Examples/README.md](Examples/README.md) covers the rest, including the
ones that do. Before opening a pull request run `./scripts/check.sh` (format, lint and tests);
[CONTRIBUTING.md](CONTRIBUTING.md) explains the tool versions and what runs automatically.

The signal processing uses a bundled copy of KISS FFT. `./scripts/test-accelerate.sh` checks the same
code with Apple's Accelerate library instead.

## Where things are

| Path | Contents |
|---|---|
| `Sources/CCyrinx` | The C core: codec, streaming, sessions and messages. The one implementation meant to ship |
| `Sources/Cyrinx` | Swift API and Mac audio |
| `Sources/CyrinxMessaging` | `SoundMessenger`, the messaging library for apps, in Swift. The Kotlin one is in `Apps/HIL/android/cyrinx-messaging` |
| `Apps/Chat` | Sample chat apps for Mac, iPhone and Android: texts, contact cards and small pictures. The iPhone app has the code for live sound, but it has run only in Apple's simulator, never on an iPhone. Two Android phones have exchanged all three with real sound; a Mac has not sent or received a picture that way |
| `Apps/HIL` | Test apps for real devices ("hardware in the loop"), and the Android audio library |
| `Examples` | Command-line programs |
| `Tests` | Automated tests and their reference data |
| [`scratch`](scratch/README.md) | Research scripts and lab notes. Useful as a record, not supported |
| `docs` | Design, results and plans. [The full list](#roadmap--documentation-map) is below |

## Origins and prior work

The techniques are standard ones from radio: many parallel tones (OFDM), known reference tones,
error-correcting codes and checksums. Sending data by sound is also well explored, for example by
minimodem, ggwave, Quiet, Google Nearby Messages, Chirp, LISNR and BatNet. What this project adds is
measured end-to-end results on ordinary devices, the methods used to diagnose failures, and a record
of what did not work. [How it compares](docs/COMPARISON.md) with the open source ones, use by use.

AI agents wrote and reviewed most of the code, website and papers under human direction.
[AI_DISCLOSURE.md](AI_DISCLOSURE.md) says who did what.

Two papers describe the work: the [Cyrinx 1.0 system paper](docs/whitepaper/cyrinx-acoustic-link.pdf)
(29 pages) and the [Cyrinx 2.0 benchmark paper](docs/whitepaper/cyrinx-2-goodput.pdf) (11 pages).

## Roadmap & documentation map

- [Glossary](docs/GLOSSARY.md): plain explanations of the signal terms, the numbered profiles and the plan's labels used in this repository. (updated 2026-12-24; update when: a profile, label or term is added)
- [Measured results in detail](docs/RESULTS.md): the main touching-distance speeds, how they were counted, what changed in 2.0, and how strong the evidence is. (updated 2026-12-24; update when: a result is added, corrected or repeated)
- [Cyrinx and other open source packages](docs/COMPARISON.md): which package suits which use, with what was measured, simulated or only claimed. (updated 2026-12-25; update when: a package is tested again, tested with real sound, or gains a feature named there)
- [Running measurements over the air](docs/BENCH.md): volumes, placements and commands for the touching-distance bench. (updated 2026-12-24; update when: the bench Mac, phones or scripts change)
- [The original transport API](docs/LEGACY_TRANSPORT.md): the slow near-ultrasonic protocol behind `CyrinxSession`, its streams, settings and status codes. (updated 2026-12-24; update when: that API changes or is removed)
- [ROADMAP.md](ROADMAP.md) — the single forward-looking, stack-ranked plan
  (canonical C convergence, streaming/on-device transport, sounding and
  negotiation, app-facing events, held-out qualification, gated PHY research,
  and special acoustic modes).
- [docs/CYRINX_3_PLAN.md](docs/CYRINX_3_PLAN.md) — the PR-sized Cyrinx 3.0
  execution plan, including dependencies, test and documentation strategy, and
  the Apple/Android chat sample.
- [CHANGELOG.md](CHANGELOG.md) — validated milestone history.
- [docs/PUBLICATION.md](docs/PUBLICATION.md) — the sequenced publication effort
  (public Apache-2.0 library, [cyrinx.org](https://cyrinx.org), arXiv paper),
  with day-to-day rationale in
  [docs/publication-journal.md](docs/publication-journal.md).
- [docs/EXPERIMENTS.md](docs/EXPERIMENTS.md) — the OTA measurement campaign and
  its live-bench findings.
- [docs/research/acoustic-throughput-review-2026-09-04.md](docs/research/acoustic-throughput-review-2026-09-04.md)
  — where the throughput actually goes: capacity bounds, what the current
  receiver leaves unused, and which alternative waveforms are worth a controlled
  comparison (fresh as of 2026-09-06).
- [docs/research/delay-spread-readout-plan.md](docs/research/delay-spread-readout-plan.md)
  — the re-plan for the stage 1G delay-spread measurement, adopting Lundeby
  truncation after two review passes rejected two home-grown validity rules
  (fresh as of 2026-09-07).
- [docs/research/garage-throughput-plan.md](docs/research/garage-throughput-plan.md)
  — the staged garage experiment program that executes EXPERIMENTS.md Tier 1 with
  no new measurement equipment, and hands its measured profiles to the Cyrinx 3.0
  Phase D items (fresh as of 2026-09-06).
- [docs/research/range-ladder-2026-11-10.md](docs/research/range-ladder-2026-11-10.md)
  — the session record for the off-contact ladder at 2.5 ft: per-band echo
  length, which guard lengths and bands decode, the clock-offset correction that
  rescues the failed captures, five-run repeats, and what was not done (fresh as
  of 2026-11-10; revisit when clock correction runs inside the receiver or the
  ladder is repeated at another distance).
- [docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md](docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md)
  — offline replay of the 2.5 ft captures: how the decoder's per-symbol pilot
  timing fit loses frames on wide, long symbols, a research fit and a
  self-estimating clock correction, five-column replay tables, simulation of
  the same fit on near-field frame shapes, and what was not done (fresh as of
  2026-11-10; revisit when the research fit is promoted or rejected, or when
  the near-field campaign captures are replayed with it).
- [docs/research/live-two-microphone-link-and-ranging-2026-11-10.md](docs/research/live-two-microphone-link-and-ranging-2026-11-10.md)
  — live session record at 2.5 ft: the blind research receiver on new
  transmissions, decoding with both phone microphones combined, two-way acoustic
  ranging, the measured path from each Mac speaker to each phone microphone
  with Shannon bounds for phase alignment and two streams, and what was not
  done (fresh as of 2026-11-10; revisit when a transmitter change for the two
  speakers is tried, ranging is checked against a tape measure, or the session
  is repeated at another distance).
- [docs/research/encoding-literature-review-2026-11-10.md](docs/research/encoding-literature-review-2026-11-10.md)
  — a literature review of modulation, equalization, synchronization and coding
  options for the off-contact range cliff and the near-field block loss, ranked,
  with each source marked read, abstract-only or not read; proposals only,
  nothing measured (fresh as of 2026-11-10; revisit when the three offline
  checks it asks for have been run on garage captures).
- [docs/research/acoustic-simulation-exploration-2026-11-10.md](docs/research/acoustic-simulation-exploration-2026-11-10.md)
  — whether to build an acoustic channel simulator, the options, a proposed
  validation gate against hardware results, and a simulated feasibility spike
  (scripts in `scratch/spikes/sim_feasibility/`); simulated numbers only (fresh
  as of 2026-11-10; revisit when garage impulse responses are retained on disk).
- [docs/research/replay-simulator-plan-2026-11-11.md](docs/research/replay-simulator-plan-2026-11-11.md)
  — a first plan for a simulator that replays the project's own measured rooms:
  what the retained desk captures allow, the build order, the checks against
  hardware results that each kind of question must pass, the captures that
  would widen it, and what is out of scope; nothing built (fresh as of
  2026-11-11; revisit when the first replay check is run, or when captures at
  another phone orientation or position exist).
- [docs/research/moving-echoes-2026-12-24.md](docs/research/moving-echoes-2026-12-24.md)
  — what movement, echo timing and noise do to the desk profiles in a synthetic
  channel (tester in `scratch/sim/`), and a defect that cut the direct sound out
  of measured channels; simulated numbers only (fresh as of 2026-12-24; revisit
  when a moving phone is recorded, or when the receiver tracks the channel
  within a frame).
- [docs/research/audio-compression-2026-12-25.md](docs/research/audio-compression-2026-12-25.md)
  — whether each signal can still be read after MP3, AAC or Opus compression, clean and in 24 simulated
  rooms, compared with ggwave (fresh as of 2026-12-25; revisit when a signal is recorded by a real phone
  or camera, or a signal changes).
- [docs/research/side-by-side-garage-2026-12-25.md](docs/research/side-by-side-garage-2026-12-25.md)
  — Cyrinx, ggwave and aicodix/modem in real sound between two still phones in one garage, alone, under
  speech or music, and after compressing the recordings (fresh as of 2026-12-25; revisit when a signal or phone changes, or in another room).
- [docs/research/open-source-modems-2026-12-25.md](docs/research/open-source-modems-2026-12-25.md)
  — Cyrinx, ggwave, aicodix/modem, Quiet, minimodem and amodem in the same 24 simulated rooms; simulated
  numbers only (fresh as of 2026-12-25; revisit when a package or a signal changes, or when they are
  compared with real sound).
- [docs/research/simulated-rooms-2026-12-24.md](docs/research/simulated-rooms-2026-12-24.md)
  — replaying one measured garage session and comparing it with what really
  decoded, and what noise and movement do in 100 made-up rooms (fresh as of
  2026-12-24; revisit when a moving device is recorded, a second room is
  replayed, or the receiver tracks the channel within a frame).
- [docs/research/dead-tones-2026-12-24.md](docs/research/dead-tones-2026-12-24.md)
  — how one tone a phone speaker cannot play made the desk receiver give up on a
  readable frame, the fix, and what it gained and lost on real recordings (fresh
  as of 2026-12-24; revisit when the pilot weighting changes, or a profile leaves
  out tones the speaker cannot play).
- [docs/research/second-microphone-2026-12-24.md](docs/research/second-microphone-2026-12-24.md)
  — what happens when the first of two microphones turns noisy partway through a
  frame, how the desk receiver now uses the second one alone, and how it avoids
  mixing two senders; mostly simulated (fresh as of 2026-12-24; revisit when a
  real recording has a microphone that turns noisy).
- [docs/research/garage-quick-turns-2026-12-25.md](docs/research/garage-quick-turns-2026-12-25.md)
  — how long 40 to 5,000 bytes take from sending to confirmed between two still phones in one
  garage, before and after the second phone may send a longer message at once, and what echoes
  still cost (fresh as of 2026-12-25; revisit with other rooms or moving phones).
- [docs/research/garage-short-sounds-2026-12-24.md](docs/research/garage-short-sounds-2026-12-24.md)
  — every attempt of a day of short texts between two still phones in one garage:
  the short control sounds against the defaults of that day, two quicker ways of taking
  turns, five conversations, about half volume, how soon a phone answers, and one
  slow text replayed (fresh as of 2026-12-24; revisit when the short sounds
  are tried in a second room, with a moving phone or an iPhone).
- [Receiver tracking and acknowledged acoustic file transfers](docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md): session record for 64 KiB files delivered to two phones with acoustic acknowledgments, the one-, two- and four-frame acknowledgment spacing sweeps, combining repeated acknowledgments, offline receiver-tracking comparisons, the zero-payload sensitivity and the whitening trials, with limits and reproduction. (updated 2026-11-22; update when: the transfer runs without USB turn scheduling, a spacing sweep is repeated with controlled host load, or a scrambler enters the codec)
- [Across desk air, 2026-11-30 and 2026-12-01](docs/research/desk-distance-2026-11-30.md): ranging to two phones, why registered profile 2 recovered nothing there, which long-guard settings decoded in each direction, the effect of speaker choice and of combining microphones, and the first transfers through the desk profiles and the streaming audio adapters. (updated 2026-12-01; update when: the placements are measured by hand, the transfers are repeated on `main`, or another placement or device is tried)
- [Cold starts and a device-pair matrix, 2026-12-02](docs/research/cold-start-matrix-2026-12-02.md): the method, fixed in advance, and every scored attempt of two idle bench devices (a Mac and two Android phones, in pairs) finding each other over sound and exchanging a short text each way with receipts by a deadline, with the stage of each failure; per-pair ranging, sweeps and known-frame recordings. One room. (updated 2026-12-02; update when: the attempts are repeated on a later `main`, in another room, or with an iPhone)
- [The message library with real sound, 2026-12-25](docs/research/message-library-garage-2026-12-25.md): 14 runs of a small app that uses only `SoundMessenger`, between two Android phones in a garage, with the time of every message and a fault that made some long ones slow. (updated 2026-12-25; update when: the library runs with a Mac, an iPhone or in another room, or the fault is fixed)
- [Gate evidence, 2026-12-01](docs/research/gate-evidence-2026-12-01.md): streaming-receiver throughput, memory and allocation counts on a Mac, a Pixel 7a and a Moto G (2026); transmitter render cost against buffer deadlines into a null sink; the desk-air captures added as cross-binding replay fixtures; how each number is defined, the commands, and which C3-09 and C3-10 gate items each meets. (updated 2026-12-01; update when: a live-audio render or capture measurement is made, a release-build APK is measured, or the decoder's allocations move into the receiver's allocator)
- [Decoder defect tests, 2026-12-02](docs/research/decoder-defect-tests-2026-12-02.md): digital tests of four receiver defects an outside reviewer claimed (timing on a stronger reflection, a dead first microphone, the sync chirp's echo in the first training symbol, the live link's self-echo gate against playout delay), each with its test, numbers, what changed and what waits, the Mac speaker-routing code path, and what was not tested. (updated 2026-12-02; update when: a claimed defect is measured over the air or on a phone, pull request #231 is decided, or a profile with a longer post-chirp gap is registered)
- [Launch push, 2026-11-30](docs/LAUNCH_PUSH_2026-11-30.md): the plan for one twelve-hour session toward Cyrinx 3.0: why off-contact decoding and the streaming contexts come first, the named workstreams, their pass-or-fail gates, the departures from the 3.0 plan and who decided them, and progress. (updated 2026-11-30; update when: a workstream lands or stops, David answers its questions, or the session ends)
- [C3-11 bootstrap bearer spike](docs/spikes/c3-11-bootstrap-bearer-20261130.md): offline, preregistered comparison of the legacy D-CSS chirp bearer and the RS(15,11) MFSK floor for discovery, acknowledgement and capability messages in simulated and recorded desk rooms; neither met the bar and the MFSK floor is selected as the conservative incumbent, by a run on the harness as merged that is compared with the earlier run. (updated 2026-12-02; update when: C3-12 implements the selected bearer, a Rank 12 symbol-duration spike reports, or the comparison is repeated over the air)
- [C3-11 spike harness](scratch/spikes/bootstrap_bearer_c3_11/README.md): the preregistration, the D-CSS port, the MFSK streaming wrapper, the campaign, its retained and control runs, and how to rerun and compare them. (updated 2026-12-02; update when: the harness or its retained results change)
- [Plan: scrambled profiles for payload-independent decoding](docs/SCRAMBLER_PLAN.md): why sparse or constant payloads fail, the decisions made, the scrambler design, its pass-or-fail gates, what is out of scope, and what has been built so far. (updated 2026-11-22; update when: another part of the design lands, the design changes, or a scrambled profile is measured over the air)
- [Desk profiles and the clock-corrected receiver](docs/DESK_PROFILES.md): registered profiles 11 to 18 for a phone across a desk, the receiver that removes the devices' clock offset before decoding, how the profile type, identity and registry views carry it, digital and retained-replay measurements, and the over-the-air screen command. (updated 2026-12-02; update when: a desk profile is screened over the air again, a desk profile's classification or the receiver changes, or another receiver is added)
- [Using the Swift batch PHY](docs/BATCH_PHY.md): how to encode and decode one frame with `BatchPHY`, the move from `BulkPHY`, payload size and content rules, raw C codes and channel layouts. (updated 2026-11-30; update when: the `BatchPHY` surface changes, a scrambled profile is qualified over the air, or C3-06 passes its merge gate)
- [The C session engine](docs/SESSION_ENGINE.md): how the serialized session reducer takes one input at a time and returns commits and effects, its lifecycle, observation cursor, discovery, control-message wire format, limits, executor contract, and where the semantic contract needed an interpretation. (updated 2026-11-30; update when: an input, effect, wire format or limit changes, or the engine is attached to a real bearer)
- [Session engine messages](docs/SESSION_MESSAGES.md): how the session engine segments, announces, sends and reassembles application messages over bulk frames, the inputs and effects a host uses, the announcement and data-block wire formats, limits, what an unauthenticated peer can still do, and contract interpretations. (updated 2026-12-02; update when: a message wire format, limit or delivery mode changes, or messages cross a real bearer)
- [Structured diagnostics](docs/DIAGNOSTICS.md): the versioned diagnostic record format and byte layout of every record kind, compatibility rules, the bounded recorder with its thread roles and overflow accounting, what is never recorded, the support-bundle layout, how to read one as JSON with `cyrinx-diag-json`, how an audio adapter adds route facts, and which layer is expected to record what. (updated 2026-12-01; update when: a record kind or limit changes, a layer starts feeding the recorder, or the receiver kinds are added)
- [Queued streaming transmitter](docs/STREAM_TX.md): the C3-10 transmitter in `cyrinx_stream_tx.h`, its output layout, thread roles, limits, memory bound, events and cancellation rules, the tests behind it, the render cost measured on a Mac, and what remains before promotion. (updated 2026-11-30; update when: the transmitter's API or limits change, a binding wraps it, or its on-device deadline gate is run)
- [Android audio adapter (C3-15)](docs/ANDROID_AUDIO.md): the `cyrinx-audio` Android library that connects AudioRecord and AudioTrack to the C streaming receiver and transmitter through JNI: ABIs, Kotlin API, thread roles, queues, playback delay, audio source choice, discontinuity handling, volume, R8 rules, the debug-only HIL commands, file-fed phone measurements, and what is not done. (updated 2026-12-24; update when: the library's API, threading or source policy changes, or the acoustic smoke transfer is run)
- [Streaming receiver (C3-09)](docs/STREAM_RX.md): the C streaming receiver's calls and thread rules, declared limits, how frames are found and handed to the batch decoder, discontinuity and reacquisition behavior, the real-time proof, the test suites, measured Mac throughput, and what is not done. (updated 2026-12-02; update when: the receiver's API, limits or detection change, or its on-device throughput is measured)
- [Apple PCM adapter (C3-14)](docs/APPLE_AUDIO.md): the Swift bindings of the streaming transmitter and receiver, the real-time C bridge, the macOS and iOS device links, the iOS audio-session configuration and its costs, interruption and route-change handling, playout timing anchors and the derived echo offset, thread and isolation rules, what the application must do, rate and routing refusals, what is recorded, the fake-device and simulator tests, the `cyrinx-air-send` and `cyrinx-air-receive` tools, what is not done, and the known faults in iOS session handling. (updated 2026-12-24; update when: the adapter API changes, it moves to its own module, the iOS path runs on a physical iPhone, or an over-the-air run is recorded)
- [Control bearer](docs/CONTROL_BEARER.md): the C3-12 bootstrap signal in the C core: wire format, message classes and their signalling, CRC choice, the named symbol geometries with airtime per class, the streaming receiver's thread roles, decision rules and limits, its Reed-Solomon code over GF(16), what a session engine calls, how each part is checked against the Python reference modem, and what is and is not established. (updated 2026-12-01; update when: another part of the bearer lands, its geometry or wire format changes, or it is run over the air)
- [The live link](docs/LIVE_LINK.md): the C object that executes the session engine's effects over the streaming transmitter and receivers and a bearer so two devices can discover each other, connect and exchange messages, reliably by default; what is connected to what, how each engine input and effect is carried out, thread and clock rules, the bearer mapping, airtime bounds and engine configuration, transfer outcomes, limits, tests, the Mac and Android tools, and what has and has not been shown. (updated 2026-12-01; update when: the engine's inputs, effects or wire format change, the bearer mapping changes, or the bench smoke run is recorded)
- [Link measurements in the C core](docs/MEASUREMENTS.md): the C3-20a measurement functions in `cyrinx_measure.h`, which outputs are measurements and which are policy, refusal states, limits, and the generated and retained-replay evidence behind them. (updated 2026-12-01; update when: a measurement or policy is added or changed, its limits change, or it is exercised on a device)
- [Batch replay on macOS and Android](Tests/BatchReplay/README.md): how to run the C, Swift and Kotlin/JNI replay comparison on host and on arm64 phones, what it checks, the faults and layouts each binding is given, the report schema and committed corpus, and where each fixture came from. (updated 2026-12-01; update when: a fixture, binding, fault or compared field is added, or the runner's toolchain requirements change)
- [Test JNI binding of the batch PHY](Tests/BatchJNI/README.md): the Kotlin test binding's profile, session and result surface, who owns what memory, which exception each failure raises, and the tests and replay lane that hold it to direct C. (updated 2026-12-01; update when: the binding's surface, ownership or exception mapping changes, or a production Android adapter replaces it)
- [Replay the November 22 file transfer experiment](scratch/garage/file_transfer/README.md): commands that rebuild the bench receiver and re-score the saved file-transfer and acknowledgment recordings from the local archive. (updated 2026-11-22; update when: the archive layout changes or a new transfer campaign reuses these scripts)
- [docs/A1_AUTO_MRC.md](docs/A1_AUTO_MRC.md) — the executed plan for auto-MRC
  in the live adaptive loop (completed 2026-07-08, PR #52; kept as the
  worked example of a plan → bench → referee cycle).

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
Copyright 2026 Primatech Paper Co LLC. The optional crypto envelope is
experimental and unaudited; see [SECURITY.md](SECURITY.md).

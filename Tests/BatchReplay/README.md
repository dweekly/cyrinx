# Batch replay on macOS and Android

The runner calls the public C batch decoder directly, through the shipping Swift BatchPHY wrapper, and through Kotlin/JNI twice: through this directory's probe (`jni.c`, `Replay.kt`), which hands the C structures across JNI as they are and so can also send the call faults below, and through the test JNI binding in `Tests/BatchJNI` (lane `Kotlin binding`), used only through its public profile, session and result surface. Before the cases run on each backend, the binding's own test suite (`BindingTests.kt`) must pass with JNI checks on; see [its README](../BatchJNI/README.md). Swift uses an internal initializer solely to load the test geometries. Registered profiles also have a public lookup by ID. The Kotlin process loads a host JNI library and runs with JNI checks enabled. All three receive the same little-endian float32 capture. The C decoder owns synchronization, receiver selection and block validity. An optional NDK lane runs the same Kotlin probe under ART on each named arm64 device. The host and Android JNI lanes also encode and decode a seeded payload on each of the eighteen registered profiles.

From the repository root on macOS, with Clang, Swift, JDK 21 and Kotlin installed, run the public fixtures with the project virtual environment. Set `KOTLINC` to the compiler executable if it is outside PATH and the usual Android Studio location.

```sh
.venv/bin/python scripts/check-batch-replay.py --digital-only
.venv/bin/python scripts/check-batch-replay.py
```

The full run requires NumPy in the virtual environment and the original local recordings. It looks for them in `$CYRINX_GARAGE_ARTIFACTS`, then `~/dev/cyrinx-artifacts/garage`, as the capture tools do; `--archive` names another directory. Its inputs and frozen expectations are in `Tests/Fixtures/conformance/november-batch.json`. Both commands write `artifacts/conformance/november-batch.json`. Use `--report` for distinct output paths. A requested recording that is absent, a digest mismatch, a binding failure or an unexpected decision fails the run. So does a list in which a case lacks its own name, names both a checkout file and a recording, or carries a field its source does not use, such as a dropout on a recording or a research expectation on a profile other than the control geometry. The report's tier says whether any recording was read. CI runs the digital subset.

## The report and the committed corpus

Every report the runner writes, passing or failed, is checked against the versioned JSON schema `Tests/Fixtures/conformance/report.schema.json` (`cyrinx-batch-replay-report/4`) before it is written. The validator is in the runner and needs no package; it implements the schema keywords the file uses and refuses any other, so the schema cannot ask for a check that is silently skipped. A report that fails its schema is written as failed, naming the fault.

`Tests/Fixtures/conformance/digital-corpus.json` is the committed result of the digital run on macOS arm64: one line per backend, binding and fixture, holding what that binding observed. On macOS, `--digital-only` with no device lanes holds its own results to it, decisions and counts exactly and metrics within each fixture's tolerance, and fails on any difference or on a result present in one and not the other. CI runs that command on a clean checkout, so the corpus is reproduced from a clean checkout on every change to the replay's inputs. After a deliberate change to the list or the decoder, regenerate it with:

```sh
.venv/bin/python scripts/check-batch-replay.py --digital-only --write-corpus Tests/Fixtures/conformance/digital-corpus.json
```

and review the diff line by line: a changed line is a changed result.

## Provenance

Every case says where its input came from. `origin` is `generated` for a checkout file, with `generator` naming the command that makes it, and `recorded` for a window of a retained recording, with a `provenance` record: acquisition date, devices, OS build, route, sample format and rate, channel order, gain and volume, pose, expected scope and custodian. The recording's hash is its `source_sha256`. A detail that was never written down at the time is the text `not recorded`, never a guess, and the report lists those fields for each recording it read under `provenance_not_recorded`. The four recordings in the list have no recorded OS build, and the November 22 ones no time of day or Mac input gain, so none of them can promote a profile or a headline claim; they are retained replays for decoder conformance only.

## Android runtime

On the Mac bench, set ANDROID_HOME to the installed SDK or use the default ~/Library/Android/sdk. The device lane uses NDK 27.2.12479018, CMake 4.1.2, SDK platform 35 and Build Tools 37.0.0. ANDROID_NDK_HOME, CYRINX_ANDROID_CMAKE and CYRINX_ANDROID_BUILD_TOOLS override their respective selections.

```sh
.venv/bin/python scripts/check-batch-replay.py --android SERIAL_A --android SERIAL_B
```

Each named device receives a temporary DEX archive, the arm64 JNI library and one fixture at a time. ART runs the Kotlin entry point under the adb shell account, with the same profile, layout and fault arguments as the host probes. The runner compares its binary result against the direct host C result and records the device fingerprint. It removes its temporary files after the run. The NDK lane uses KISS. The JNI binding uses Java-owned arrays and holds native pointers only for the duration of a batch call. A malformed profile argument or an empty channel raises IllegalArgumentException. A status from the C core, an unregistered profile ID included, is returned in the result rather than thrown. A refused call that wrote its output buffers raises IllegalStateException. This probe exercises Android runtime interoperability without invoking microphone or speaker APIs.

## What each binding reports

Every binding writes one record per decode, laid out in `Packet.h`: the status, the profile identity and ID, the selected receiver and reason, total and valid block counts, the required validity and payload capacities, the frame length, clipping and non-finite evidence counts, logical samples decoded, payload bytes produced, the EVM and the two pilot residuals, then the ordered mask and the payload. That is every field of the C result except the caller's own size and version and the encode-only sample count. A capture the decoder refuses before reading it is a result too: its record is the status alone. A decode that fails after reading the capture writes evidence, and that is compared: the `late-chirp` fixture starts so late that only the preamble remains, and every binding must report the decode-failure status with the profile's identity and ID, its block count and required capacities, the samples read, the evidence counts, the same metric values, and nothing produced.

The runner compares each record with the list field by field. Status, identity, decisions, counts, the mask and the valid bytes compare exactly. The three floating-point metrics compare against a value and a tolerance declared for that fixture. A metric the decoder reports as not evaluated is written as `inf` and must match as such. Bindings that share one C build must also produce byte-identical records. The Android lane and the sanitized build are separate builds, so they are held to the same exact decisions and to the metric tolerances.

On the KISS lane the direct C probe is also built with AddressSanitizer and UndefinedBehaviorSanitizer and run on every fixture. A report from either ends the run.

`check-memory-failures.py` builds `memory.c` with the C core and both sanitizers, refuses each request the codec makes for memory in turn while encoding and decoding one frame, and requires every such call to fail with a status or to give the complete result. With `memory-link.c` it does the same while a live link is created. It also joins two links in memory, without sound, and refuses one in five of the requests they make while they pass a message: the sender must hear one outcome, and "confirmed" only if the message arrived unharmed. On Linux it also fails when a refused request leaves memory behind.

Generated faults in the capture sit beside the dropout case: a capture cut shorter than one frame, which every binding must reject with the invalid-argument status; a capture holding one not-a-number sample, counted as non-finite evidence; a capture overdriven eightfold and clamped, counted as clipping evidence; and `spliced-capture`, a discontinuity in which one sample is missing at sample 20,000, so time jumps forward inside the frame. The batch input cannot say that a span is missing, so the decoder sees one continuous capture; every binding must report the same partial result, mask `0110`, whose two valid blocks are the transmitted bytes at their own offsets.

## Channel layouts

A probe is told the layout as its third argument: `1` for one channel, `2` for two channels interleaved sample by sample, and `planar` for two channels stored one after the other, which each binding hands to the C core as two separate channel views. `two-mic-planar` is the complementary pair of `two-mic-recovery` in planar form and must give the same result. `odd-interleaved-tail` is that pair interleaved with one extra sample at the end, as a recorder cut off between the two samples of a pair would leave it. No binding may refuse it or round it: each hands the whole buffer to the C core, which aligns the two channels to the shorter, and every binding must report the same result and the same logical sample count as `two-mic-recovery`.

## Faults in the call

Some faults are not in the audio but in the call. A probe takes an optional fourth argument naming one, defined in `Profiles.h`, and applies it to its own call, so that every binding is asked the same wrong question:

| Case | Fault | Every binding must report |
|---|---|---|
| `unknown-registered-profile`, `unknown-registered-profile-max` | profile ID 19, and the largest registry key, 4294967295; neither is registered | not found (-11), nothing else |
| `stale-profile-hash` | one byte of the looked-up profile's identity changed | invalid argument (-1), nothing else |
| `wrong-profile-abi` | the profile's ABI version one past the one the library implements | invalid argument (-1), nothing else |
| `undersized-profile-prefix` | the profile's `struct_size` one byte short, on the v1 test-geometry path | invalid argument (-1), nothing else |
| `short-payload-capacity` | a payload buffer one byte shorter than the frame | buffer too small (-3) with the capacity fields the caller needs |

"Nothing else" is checked: every other field of a refused call's record must be zero. C and JNI also fill their output buffers with a sentinel before a faulted call and fail if the call wrote them. Swift meets a damaged profile where it meets every profile, when `BatchPHY.Profile` validates it, and reports the same status as a typed failure. Swift cannot express a short buffer, because `BatchPHY` sizes its outputs from the profile's own capacity query, so the list sets the Swift cell of `short-payload-capacity` aside with that reason. The test binding meets a stale identity when a session opens it and reports the C status as `CyrinxStatusException`; it sets each structure's size and version itself and sizes its own outputs, so its cells of `wrong-profile-abi`, `undersized-profile-prefix` and `short-payload-capacity` are set aside the same way. The report lists every cell set aside under `not_applicable`; no other is.

## Registered profiles

A case names its profile in one of two ways. `profile` is the key of a test geometry in `Profiles.h`, decoded through the v1 profile type and entry point. `registered_profile` is a registered ID, looked up in the library's registry through the v2 type and decoded through the v2 entry point, which is how a scrambled profile is reached. The list's `registered_profiles` gives the identity and frame length each such profile must report, and a probe is told the profile as `registered:<id>`.

Before any case runs, each probe on each host backend is given five malformed profile arguments, such as an ID that is not a number, an ID one past the largest registry key, or an unknown test-geometry key, and must exit with an error. A probe that fell back to some other profile would report a result from a decoder the case never asked for. A well-formed ID that is not registered is not malformed: it is the `unknown-registered-profile` case below, and every binding reports the registry's not-found status for it.

## A replay of every registered profile

`generated-registered-1` to `generated-registered-18` give each registered profile, desk profiles 11 to 18 included, its own replay, in `Tests/Fixtures/conformance/generated/`. Each is one frame encoded by the C batch encoder from a payload seeded by the profile's ID, passed through a fixed synthetic channel (two echoes of 11 and 29 samples, a gain of 0.7, noise 35 dB below the frame) and rounded to 16-bit PCM. They are generated inputs, made with no loudspeaker, microphone or room, and say nothing about how a profile behaves over the air. Every block of every frame must decode, and the valid-byte hash each case names is the hash of the transmitted payload, written by the generator, not of any decoder's output. The command that makes them also checks them:

```sh
.venv/bin/python scripts/generate-conformance-replays.py verify   # regenerate and compare, byte for byte
.venv/bin/python scripts/generate-conformance-replays.py emit     # rewrite them and print what the list needs
```

`verify` fails if the encoder, the channel or the generator no longer makes the committed bytes. CI runs it.

Two cases use registered profile 8, the scrambled twin of profile 3. Their capture, `Tests/Fixtures/conformance/registered-8-sparse.f32`, is one clean frame made by the Python reference modem, not by the C core, with a payload of eight data bytes at the head of each otherwise-zero block. Unscrambled, such a payload recovers no block. The first case requires all 107 blocks. The second applies the dropout of the dropout case, which loses 29 blocks, and requires the other 78 at their own offsets; its valid-byte hash was computed from the transmitted payload, not from a decoder's output. Regenerate or check the capture with:

```sh
.venv/bin/python scratch/hw20k/scrambled_replay_capture.py verify
```

One case uses registered profile 13, a desk profile (docs/DESK_PROFILES.md) whose receiver estimates and removes the two devices' clock offset. Its capture, `Tests/Fixtures/conformance/registered-13-clock-offset.f32`, is one frame made by the Python reference modem with a random payload and passed through a channel written in the generator: an echo tail reaching 30 ms, a 45 ppm clock offset and noise 25 dB down. Each binding looks profile 13 up by ID, so it decodes with the profile's own receiver, and must recover all 32 blocks; the valid-byte hash is the transmitted payload's. The released receiver recovers 23 of the 32 from the same capture (package test `replayFixtureNeedsTheClockCorrectedReceiver`). Regenerate or check it with:

```sh
.venv/bin/python scratch/hw20k/desk_replay_capture.py verify
```

## Negative controls

`check-negative-controls.py` builds and runs the probes once, then changes one field of one stored record at a time and judges that record again. The first six change the Swift record of the dropout fixture: a payload byte, a mask position, a count, a required capacity, an identity byte, and the EVM by more than its tolerance. The rest cover each kind of case added since, each in some binding: the status of each refused call, a field of a refused call that must be zero, the capacity a short buffer reports, the logical sample count of the odd tail, the planar mask, a spliced payload byte, and the identity and mask of a generated replay. Each must fail and name the backend, binding, fixture and field, and the failed metric comparison must appear in the report. A control aimed at a record the run does not produce, or at a cell the list sets aside, is refused instead of passing untested. One changed line in a copy of the committed corpus must fail its comparison too. `check-mask-order.py` reverses the mask inside the Kotlin source instead, and `check-manifest-validation.py` covers malformed lists and damaged reports.

## Regenerating expectations

`--observe` records what every lane reports without comparing it. Counts and metric values in the list were taken from the KISS direct C record of such a run on 2026-11-22, across the host builds, the sanitized build and both phones. The widest difference in any metric between those builds was 2e-12, and each tolerance is 1e-9. The metric values of the cases added on 2026-11-30 (the splice and the generated replays) came the same way from the host builds and the sanitized build only; the phones had not yet run them, and the widest difference between host builds was under 1e-14. Decisions are never taken from the decoder: a new mask must be checked against the transmitter's bytes, as the generated faults were against the golden payload and the generated replays against the payload their generator wrote.

## Swift concurrency

The replay probes are single-threaded. `Tests/CyrinxTests/BatchPHYConcurrencyTests.swift` shares one profile and one interleaved capture between eight concurrent decodes, and encodes every registered profile concurrently; `./scripts/test-sanitizers.sh` runs it, with the rest of the package tests, under ThreadSanitizer.

## Reading the results

The runner checks profile identity, receiver selection, selection reason, ordered CRC mask and the SHA-256 of the concatenated valid 256-byte blocks against fixed expectations. Within each FFT backend it also compares all returned payload bytes across bindings, including bytes in invalid slots. Mask strings are in payload order, with the first slot on the left. Comparing only counts would miss a reversed or shifted mask. Broader device coverage and streaming remain open.

The digital inputs come from the existing independent golden-vector generator. The dropout case sets the first eight samples of each 512-sample period to zero, including in the preamble. The two-microphone cases align the golden channels to their common length and interleave them. They exercise complementary microphone frequency responses in both orders and two copies of the primary microphone. The duplicate case should select the primary and recover zero blocks. The complementary pair should select maximum-ratio combining and recover all four.

The two November 10 windows come from the Pixel downlink desk capture at 48 kHz. The manifest pins the original NPZ, array key, zero-based start, length and the exact float32 window. The source bytes came from the ladder's NumPy generator with seed 106, with consecutive draws for the two frames. Expected valid-byte hashes were checked against those original source blocks. The test geometries live in Profiles.h and use private fixture IDs.

The November 22 windows are the first control frames of the Pixel and Moto reverse-link probes recorded by the Mac microphone. The windows include 3,072 samples before the acquired chirp. The source and PCM hashes capture the conversion from the recorded NumPy array to little-endian float32. The transmitted payloads use the original probe seeds 221100 and 221110. Each window has two expected outcomes. The shipped batch decoder recovers zero blocks and the separate research C decoder with blind clock correction and coherent pilot fitting recovers all four. The verifier supplies expected bytes only after decoding. The research results use KISS and are reported separately from cross-binding parity.

The twelve `desk-air-*` windows are over-the-air captures from the screen of desk profiles 11, 12 and 13 on 2026-12-01 (`desk-air-20261201-{11,12,13}` in the archive): the Mac's built-in speakers sent four frames per profile while the Pixel 7a, about 63 cm away, and the Moto G (2026), about 20 cm away, recorded. For each profile and phone there is the first dense control and the first record frame (slots 0 and 1). Each case names the phone's original recording (`<serial>.pcm`, int16 with two channels interleaved, 48 kHz) by archive-relative path and SHA-256, and the window the screen's `score` function in `scratch/garage/scrambler_air_screen.py` (revision 61a05da) cut from it: the window is 3,072 samples before the frame's chirp to 8,000 after its end, at one alignment for the whole capture. A `.pcm` recording is converted as the screen converted it, sample / 32768 as float32. The Moto G reports one microphone on both channels, so its cases decode channel 0 alone; the Pixel's carry `"channels": 2` and decode both microphones interleaved. The expected masks and metrics are the direct C decoder's; every block it reports valid was checked against the bytes the screen transmitted before the case was written. All recover every block except the Pixel's profile 12 record, which loses one of 42, as the screen recorded. Provenance per case (devices, builds, volume, pose, cut, custodian, hashes) is in `Tests/Fixtures/conformance/desk-air-20261201.provenance.json`. Regenerate or check the cases and that record with:

```sh
.venv/bin/python scratch/garage/desk_air_replay_fixtures.py verify
```

`--digital-only` prints the names of the recordings it skips. The report does not list them: its versioned schema has no field for them, and its `tier` is `digital`.

To change a fixture, retain its prior manifest, document the capture or digital transformation, and independently verify the new mask's valid bytes against the transmitter. Comparing several bindings to one another alone cannot establish that the decoder recovered the right data.

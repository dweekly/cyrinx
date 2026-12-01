# Batch replay on macOS and Android

The runner calls the public C batch decoder directly, through the shipping Swift BatchPHY wrapper, and through Kotlin/JNI. Swift uses an internal initializer solely to load the test geometries. Registered profiles also have a public lookup by ID. The Kotlin process loads a host JNI library and runs with JNI checks enabled. All three receive the same little-endian float32 capture. The C decoder owns synchronization, receiver selection and block validity. An optional NDK lane runs the same Kotlin probe under ART on each named arm64 device. The host and Android JNI lanes also encode and decode a seeded payload on each of the fifteen registered profiles.

From the repository root on macOS, with Clang, Swift, JDK 21 and Kotlin installed, run the public fixtures with the project virtual environment. Set `KOTLINC` to the compiler executable if it is outside PATH and the usual Android Studio location.

```sh
.venv/bin/python scripts/check-batch-replay.py --digital-only
.venv/bin/python scripts/check-batch-replay.py
```

The full run requires NumPy in the virtual environment and the original local recordings. It looks for them in `$CYRINX_GARAGE_ARTIFACTS`, then `~/dev/cyrinx-artifacts/garage`, as the capture tools do; `--archive` names another directory. Its inputs and frozen expectations are in `Tests/Fixtures/conformance/november-batch.json`. Both commands write `artifacts/conformance/november-batch.json`. Use `--report` for distinct output paths. A requested recording that is absent, a digest mismatch, a binding failure or an unexpected decision fails the run. So does a list in which a case lacks its own name, names both a checkout file and a recording, or carries a field its source does not use, such as a dropout on a recording or a research expectation on a profile other than the control geometry. The report's tier says whether any recording was read. CI runs the digital subset.

## Android runtime

On the Mac bench, set ANDROID_HOME to the installed SDK or use the default ~/Library/Android/sdk. The device lane uses NDK 27.2.12479018, CMake 4.1.2, SDK platform 35 and Build Tools 37.0.0. ANDROID_NDK_HOME, CYRINX_ANDROID_CMAKE and CYRINX_ANDROID_BUILD_TOOLS override their respective selections.

```sh
.venv/bin/python scripts/check-batch-replay.py --android SERIAL_A --android SERIAL_B
```

Each named device receives a temporary DEX archive, the arm64 JNI library and one fixture at a time. ART runs the Kotlin entry point under the adb shell account. The runner compares its binary result against the direct host C result and records the device fingerprint. It removes its temporary files after the run. The NDK lane uses KISS. The JNI binding uses Java-owned arrays and holds native pointers only for the duration of a batch call. Invalid profile IDs and layouts raise IllegalArgumentException. Native decode failures raise IllegalStateException. This probe exercises Android runtime interoperability without invoking microphone or speaker APIs.

## What each binding reports

Every binding writes one record per decode, laid out in `Packet.h`: the status, the profile identity and ID, the selected receiver and reason, total and valid block counts, the required validity and payload capacities, the frame length, clipping and non-finite evidence counts, logical samples decoded, payload bytes produced, the EVM and the two pilot residuals, then the ordered mask and the payload. That is every field of the C result except the caller's own size and version and the encode-only sample count. A capture the decoder refuses before reading it is a result too: its record is the status alone. A decode that fails after reading the capture writes evidence, and that is compared: the `late-chirp` fixture starts so late that only the preamble remains, and every binding must report the decode-failure status with the profile's identity and ID, its block count and required capacities, the samples read, the evidence counts, the same metric values, and nothing produced.

The runner compares each record with the list field by field. Status, identity, decisions, counts, the mask and the valid bytes compare exactly. The three floating-point metrics compare against a value and a tolerance declared for that fixture. A metric the decoder reports as not evaluated is written as `inf` and must match as such. Bindings that share one C build must also produce byte-identical records. The Android lane and the sanitized build are separate builds, so they are held to the same exact decisions and to the metric tolerances.

On the KISS lane the direct C probe is also built with AddressSanitizer and UndefinedBehaviorSanitizer and run on every fixture. A report from either ends the run.

Three generated faults sit beside the dropout case: a capture cut shorter than one frame, which every binding must reject with the invalid-argument status; a capture holding one not-a-number sample, counted as non-finite evidence; and a capture overdriven eightfold and clamped, counted as clipping evidence.

## Registered profiles

A case names its profile in one of two ways. `profile` is the key of a test geometry in `Profiles.h`, decoded through the v1 profile type and entry point. `registered_profile` is a registered ID, looked up in the library's registry through the v2 type and decoded through the v2 entry point, which is how a scrambled profile is reached. The list's `registered_profiles` gives the identity and frame length each such profile must report, and a probe is told the profile as `registered:<id>`.

Before any case runs, each probe on each host backend is given five profile arguments that name nothing, such as an unregistered ID or a key that is not a number, and must exit with an error. A probe that fell back to some other profile would report a result from a decoder the case never asked for.

Two cases use registered profile 8, the scrambled twin of profile 3. Their capture, `Tests/Fixtures/conformance/registered-8-sparse.f32`, is one clean frame made by the Python reference modem, not by the C core, with a payload of eight data bytes at the head of each otherwise-zero block. Unscrambled, such a payload recovers no block. The first case requires all 107 blocks. The second applies the dropout of the dropout case, which loses 29 blocks, and requires the other 78 at their own offsets; its valid-byte hash was computed from the transmitted payload, not from a decoder's output. Regenerate or check the capture with:

```sh
.venv/bin/python scratch/hw20k/scrambled_replay_capture.py verify
```

One case uses registered profile 13, a desk profile (docs/DESK_PROFILES.md) whose receiver estimates and removes the two devices' clock offset. Its capture, `Tests/Fixtures/conformance/registered-13-clock-offset.f32`, is one frame made by the Python reference modem with a random payload and passed through a channel written in the generator: an echo tail reaching 30 ms, a 45 ppm clock offset and noise 25 dB down. Each binding looks profile 13 up by ID, so it decodes with the profile's own receiver, and must recover all 32 blocks; the valid-byte hash is the transmitted payload's. The released receiver recovers 23 of the 32 from the same capture (package test `replayFixtureNeedsTheClockCorrectedReceiver`). Regenerate or check it with:

```sh
.venv/bin/python scratch/hw20k/desk_replay_capture.py verify
```

## Negative controls

`check-negative-controls.py` changes one field of the Swift record for the dropout fixture, six times: a payload byte, a mask position, a count, a required capacity, an identity byte, and the EVM by more than its tolerance. Each run must fail and name the backend, binding, fixture and field, and the failed metric comparison must appear in the report. A control aimed at a record the run does not produce is refused instead of passing untested. `check-mask-order.py` reverses the mask inside the Kotlin source instead, and `check-manifest-validation.py` covers malformed lists.

## Regenerating expectations

`--observe` records what every lane reports without comparing it. Counts and metric values in the list were taken from the KISS direct C record of such a run on 2026-11-22, across the host builds, the sanitized build and both phones. The widest difference in any metric between those builds was 2e-12, and each tolerance is 1e-9. Decisions are never taken from the decoder: a new mask must be checked against the transmitter's bytes, as the generated faults were against the golden payload.

## Reading the results

The runner checks profile identity, receiver selection, selection reason, ordered CRC mask and the SHA-256 of the concatenated valid 256-byte blocks against fixed expectations. Within each FFT backend it also compares all returned payload bytes across bindings, including bytes in invalid slots. Mask strings are in payload order, with the first slot on the left. Comparing only counts would miss a reversed or shifted mask. Broader device coverage and streaming remain open.

The digital inputs come from the existing independent golden-vector generator. The dropout case sets the first eight samples of each 512-sample period to zero, including in the preamble. The two-microphone cases align the golden channels to their common length and interleave them. They exercise complementary microphone frequency responses in both orders and two copies of the primary microphone. The duplicate case should select the primary and recover zero blocks. The complementary pair should select maximum-ratio combining and recover all four.

The two November 10 windows come from the Pixel downlink desk capture at 48 kHz. The manifest pins the original NPZ, array key, zero-based start, length and the exact float32 window. The source bytes came from the ladder's NumPy generator with seed 106, with consecutive draws for the two frames. Expected valid-byte hashes were checked against those original source blocks. The test geometries live in Profiles.h and use private fixture IDs.

The November 22 windows are the first control frames of the Pixel and Moto reverse-link probes recorded by the Mac microphone. The windows include 3,072 samples before the acquired chirp. The source and PCM hashes capture the conversion from the recorded NumPy array to little-endian float32. The transmitted payloads use the original probe seeds 221100 and 221110. Each window has two expected outcomes. The shipped batch decoder recovers zero blocks and the separate research C decoder with blind clock correction and coherent pilot fitting recovers all four. The verifier supplies expected bytes only after decoding. The research results use KISS and are reported separately from cross-binding parity.

The twelve `desk-air-*` windows are over-the-air captures from the screen of desk profiles 11, 12 and 13 on 2026-12-01 (`desk-air-20261201-{11,12,13}` in the archive): the Mac's built-in speakers sent four frames per profile while the Pixel 7a, about 63 cm away, and the Moto G (2026), about 20 cm away, recorded. For each profile and phone there is the first dense control and the first record frame (slots 0 and 1). Each case names the phone's original recording (`<serial>.pcm`, int16 with two channels interleaved, 48 kHz) by archive-relative path and SHA-256, and the window the screen's `score` function in `scratch/garage/scrambler_air_screen.py` (revision 61a05da) cut from it: the window is 3,072 samples before the frame's chirp to 8,000 after its end, at one alignment for the whole capture. A `.pcm` recording is converted as the screen converted it, sample / 32768 as float32. The Moto G reports one microphone on both channels, so its cases decode channel 0 alone; the Pixel's carry `"channels": 2` and decode both microphones interleaved. The expected masks and metrics are the direct C decoder's; every block it reports valid was checked against the bytes the screen transmitted before the case was written. All recover every block except the Pixel's profile 12 record, which loses one of 42, as the screen recorded. Provenance per case (devices, builds, volume, pose, cut, custodian, hashes) is in `Tests/Fixtures/conformance/desk-air-20261201.provenance.json`. Regenerate or check the cases and that record with:

```sh
.venv/bin/python scratch/garage/desk_air_replay_fixtures.py verify
```

`--digital-only` prints the names of the recordings it skips and lists them under `skipped` in the report.

To change a fixture, retain its prior manifest, document the capture or digital transformation, and independently verify the new mask's valid bytes against the transmitter. Comparing several bindings to one another alone cannot establish that the decoder recovered the right data.

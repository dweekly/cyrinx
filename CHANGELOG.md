# Changelog

Validated, backward-looking milestones — what was built, measured, and proven,
by date. Forward-looking work lives in [ROADMAP.md](ROADMAP.md). The repository
has public v1.0.0 and v2.0.0 releases; intervening research milestones remain
date-labelled.
Detailed evidence for every claim is in the cited document and its reproduction
commands or content hashes.

## Unreleased — live messages between devices, 2026-12-02 to 2026-12-24

Experimental. The over-the-air results are from one desk in one room.

- **Idle devices find each other and exchange a message by sound.** A Mac and
  two Android phones, in pairs, passed 23 of 30 timed attempts on 2026-12-02,
  from `main`: 14 of 15 near full volume and 9 of 15 at about half. A repeat
  series stopped early (3 passes, one attempt cut off), and the Mac was also
  doing unrelated work. Half the
  receipts took longer than about 70 seconds. A separate test build that sent
  the control messages as sequences of tones completed 0 of 20, on a busy Mac
  ([study](docs/research/cold-start-matrix-2026-12-02.md)).
- **The live link** (PRs #156 to #161, #181), which joins listening, sending
  and the conversation rules, with a Mac command-line tool and Android commands
  ([docs/LIVE_LINK.md](docs/LIVE_LINK.md)).
- **Each frame-level session answers its own peer.** A session made with
  `cyrinx_open` answers a peer's handshake at most once a second. That limit was
  shared by every session in the process, so one session's answer kept the
  others silent for a second.
- **Streaming audio in** (PRs #135, #136, #217) and adapters for macOS (PR
  #140) and Android (PRs #142, #199 to #201)
  ([receiver](docs/STREAM_RX.md), [macOS](docs/APPLE_AUDIO.md),
  [Android](docs/ANDROID_AUDIO.md)). From a file on a Pixel 7a, the receiver
  processed at least 22.7 seconds of audio per second of processor time
  (PR #224).
- **Sound leaves an Android phone sooner.** From handing over a sample to
  recording it with the phone's own microphone went from about 470 to 275 ms on a Pixel 7a and from about 493 to
  204 ms on a Moto G (2026), with no gap in the sound and every frame decoded
  ([measurements](docs/ANDROID_AUDIO.md#playback-delay)).
- **Connections, turns and messages in the session engine** (PRs #166, #168,
  #170 to #172): choosing which device leads, best-effort messages, and
  reliable ones with receipts.
- **Chat apps on the live link** (PRs #169, #175 to #179, #242) for macOS and
  Android ([Apps/Chat/LIVE.md](Apps/Chat/LIVE.md)).
- **Contact cards in the chat apps**, on macOS, iOS and Android, checked by
  shared test files and in simulation. Not yet sent over the air
  ([format](Apps/Chat/ENVELOPE.md)).
- **Connecting without needless waits.** The first message follows the
  acceptance at once, where 3 to 6 seconds of silence and an empty turn came
  first, and a lone greeting is answered at once. In simulation a short text
  each way between two phones, from the start of both to the second receipt,
  takes 53 seconds instead of 72 (means of 10 and 20 runs, all completed). Not
  yet tried over the air (PR #289).
- **Small pictures in the chat apps**, with progress, stop and going on after a
  lost connection. Tested in simulation only
  ([format](Apps/Chat/ENVELOPE.md), [times](Apps/Chat/LIVE.md)).
- **Sends tied to a connection** (`cyrinx_link_send_on`): the link refuses a
  message whose connection has ended, instead of moving it to the connection
  that took its place. `cyrinx_link_mailbox_peek_entry` says on which connection
  a received message arrived, and what its device called itself. Neither proves
  who is there. Both are available on Android too.
- **An Android chat app to install and start by hand**, built by CI and
  unpublished. It chats with a Mac in live mode; two Android phones can't chat
  yet. Nothing listens or plays before the person taps "Chat by sound"
  ([how](Apps/Chat/LIVE.md)).
- **Session engine repairs** (issue #220; PRs #232, #239, #244, #248, #253,
  #255, #257, #258, #260). A pairing that could never carry a message is
  refused at the start, a graceful disconnect tries to send a receipt it owes before closing, and internal
  limits end the session cleanly where the library used to abort the program.
  Simulation only.
- **"Failed" now needs proof** (PR #262, decided 2026-12-24): a reliable
  message that was sent whole and got neither a receipt nor a refusal ends
  `unconfirmed`, unless an acknowledgement composed after every frame can have
  been decoded names a missing part. Before, any acknowledgement after the last frame was enough,
  and a delivered message could be reported lost. One rare way for that to
  happen remained, and PR #270 fixed it in the live link (issue #263). No wire change. Simulation
  only ([rules](docs/SESSION_MESSAGES.md)).
- **Frames can be timed from an arrival earlier than the loudest** (PR #231),
  if it is strong enough to trust. This matters when an echo is stronger than
  the direct sound. This changes
  the decoded results of some retained recordings.
- **Decoding takes a half to a third of the processor time** (PR #271),
  measured on Linux with simulated frames. The speeds quoted above are from
  before this.
- **A control frame no longer hides the frame behind it** (PR #275): with tones
  for control messages, the receiver could take the end of one for the start of
  a bulk frame, wait a whole frame for it, and miss a real one. A 40-byte message
  each way with 240 ms tones takes 52 s in simulation instead of 77 s.
  Simulation only ([link](docs/LIVE_LINK.md)).
- **Devices of the same kind can connect** (PR #277, issue #230): the live link
  can listen for two sound formats at once, and the Mac chat, `cyrinx-air-link`,
  the Android chat and the Android `link` command now listen for both that Macs
  and phones send. Before, two Macs or two phones never heard each other. Two
  phones then passed 7 of 8 timed attempts; two Macs are untested over the air.
  No wire change ([rules](docs/LIVE_LINK.md)).
- **An experimental receiver that follows changing echoes**, off unless a
  program asks for it. It takes over when the usual one leaves a frame
  unfinished. On 546 recorded frames, with no device moved on purpose, it read
  424 whole where the usual receiver read 290. It takes
  seconds of processor time per frame
  ([how and how well](scratch/moving/README.md)).
- **Heavy Mac tests run on GitHub's machines** (PRs #261, #266).

## Unreleased — landing, 2026-12-01 to 2026-12-02

Pull requests from the launch push that merged afterwards. All of it is
experimental, and none of it had been sent over the air from `main` when it
merged; the entry above records what has been since.

- **A device moving at a steady speed** (2026-12-24): when the clock search of
  the desk receiver does not settle, it now looks wider. In simulation that
  takes steady movement from about 10 cm/s to about 70 cm/s, and frames that
  settled before decode exactly as they did. No wire change. Simulation only
  ([table](docs/DESK_PROFILES.md)).
- **An infinite sample no longer hides a good frame** (#94, 2026-12-24): the
  search for a frame's start skips positions that touch a NaN or infinite
  sample. NaN was already skipped, by a search that took far longer; both now
  take the fast one.
- **Streaming control-bearer receiver** (PRs #148, #165):
  `cyrinx_control_rx_*`, mono or stereo, with limit, simulated-channel and
  false-detection suites. Simulation only.
- **Active measurements** (PRs #150, #153, #163): sine-sweep impulse response
  and noise floor, delay spread and a versioned guard policy, and two-way
  ranging. The clock-offset measurement is held in draft PR #189.
- **Diagnostic bundles** (PRs #167, #180): a support-bundle writer and
  validating reader, and a JSON export with a schema and `cyrinx-diag-json`.
- **Transmitter and conformance tests** (PRs #134, #125, #133): the streaming
  transmitter against the batch reference, the open replay conformance
  items, and a test JNI binding of the batch PHY.
- **Bootstrap bearer comparison** (PRs #131, #130), offline: neither the
  legacy D-CSS chirp bearer nor the RS(15,11) MFSK floor met the
  preregistered bar; the MFSK floor is selected by the fallback rule, from
  run 4 on the harness as merged
  ([write-up](docs/spikes/c3-11-bootstrap-bearer-20261130.md)).
- **Linux gates on GitHub-hosted runners** (PR #129), and the desk profile
  doc and screen script (PR #147).

## Unreleased — launch push, 2026-11-30 to 2026-12-01

What merged to `main` in the session recorded in
[docs/LAUNCH_PUSH_2026-11-30.md](docs/LAUNCH_PUSH_2026-11-30.md). Work from
that session that is still in open pull requests is not listed here.

- **Why registered profile 2 recovered nothing across a desk, and what does
  decode.** With a Moto G about 20 cm and a Pixel 7a about 63 cm from a
  MacBook Pro, profile 2 and its scrambled twin recovered no block; much of
  the sound arrives after their 5 ms guard. Settings with 43 to 171 ms guards
  decoded in both directions
  ([docs/research/desk-distance-2026-11-30.md](docs/research/desk-distance-2026-11-30.md)).
- **A clock-corrected receiver in the C core** (PR #132). The research
  decoder's clock-offset estimate, resampler and coherent pilot fit moved
  into `Sources/CCyrinx`, chosen per decode. The released receiver's results
  are unchanged.
- **Desk profiles 11 to 15** (PR #137): long-guard, scrambled, experimental,
  each naming the clock-corrected receiver, in a new whole-registry view;
  existing views, profiles and digests are unchanged. An over-the-air screen
  of profiles 11, 12 and 13 through the batch decoder passed on both phones
  at those placements on 2026-12-01, with one block of 42 lost in one Pixel
  7a frame. That is one desk and one run per profile; it qualifies nothing.
- **A queued streaming transmitter in C** (PR #127), experimental:
  `cyrinx_stream_tx`. Its render call makes no allocation in the tests'
  instrumented check, measured on the Mac.
- **The control bearer's codec and transmitter in C** (PRs #141, #146),
  experimental: RS(15,11) over GF(16) and an MFSK encoder with three named
  symbol geometries, equal to the Python reference on generated vectors. No
  receiver is on `main` and none of it has been sent over the air.
- **A session engine core and discovery in C** (PRs #139, #149, #154, #162),
  experimental: a reducer with no clock, threads or audio of its own, and
  discovery by 16-byte beacons. Tested in simulation only.
- **Passive measurements in C** (PR #145), experimental: level, band noise,
  clipping, and whether two channels are one microphone.
- **Diagnostic records in C** (PRs #155, #164), experimental: a versioned
  record format, a bounded recorder, and record kinds for the parts of the
  stack on `main`. A record keeps a payload's length and SHA-256, never its
  bytes. Nothing feeds the recorder yet.

## Unreleased — over-the-air screen of the scrambled profiles: no answer

- **The screen ran and could not answer.** The Mac played dense control
  frames and 128-byte records, on scrambled profiles 7 and 6 and their
  unscrambled parents, to a Pixel 7a and a Moto G as they lay on the bench.
  No frame decoded on either phone, including the dense controls of the
  unscrambled profile 1, so the runs say nothing about recovery. The
  measurements taken did not isolate the cause
  ([NEGATIVE_FINDINGS entry 28](docs/NEGATIVE_FINDINGS.md)).
- **The recordings show the scrambler's effect on level.** An unscrambled
  short record went out about 5 dB below a dense frame and arrived 4 to 5 dB
  below; the scrambled one went out and arrived at the dense frame's level.
- The screen is still open. It needs the phones placed where the parent
  profiles decode, by someone at the bench.

## Unreleased — scrambled profiles in Swift, Kotlin and the replay

- **`BatchPHY` offers the scrambled profiles.** `Profile(id:)` finds IDs 6
  to 10, `Profile.registeredIncludingScrambled()` lists all ten, and
  `Profile.registered()` still returns the five unscrambled ones. On a
  scrambled profile `BatchPHY.encode` accepts a payload of any length up to
  the frame's capacity and fills the remainder with zeros; the frame carries
  no length, so the decoder returns the whole frame. Unscrambled profiles
  still require a full frame. [docs/BATCH_PHY.md](docs/BATCH_PHY.md).
- **A scrambled registered profile is in the cross-binding replay.** One
  frame of profile 8, made by the Python reference modem with a mostly-zero
  payload, decodes identically through C, Swift and Kotlin/JNI on both FFT
  backends, under the sanitizers, on a Pixel 7a and a Moto G, and as a
  32-bit x86 program: 107 of 107 blocks. A damaged copy keeps 78 blocks at
  their own offsets.
- **The tall peaks are gone, by measurement.** Before the clip can act, the
  peak-to-RMS ratio of profiles 6 to 10 is 4.2 to 5.0 for the zero, short,
  sparse and 0xff payloads. The unscrambled profiles' zero frame reads at
  least 10 on the same measurement.
- None of this had been sent over the air; the entry above records the
  first attempt.

## Unreleased — scrambled profiles in the C core

- **Profiles 6 to 10 are profiles 1 to 5 with a payload scrambler.** The
  sender XORs each frame's payload and CRC bits with a fixed pseudorandom
  pattern before coding, and the receiver removes it. In digital loopback
  they recover every block of an all-zero frame, a 128-byte record padded
  with zeros and a sparse frame, which their parents lose entirely
  ([NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md)). They are
  experimental: none has been sent over the air.
- **They are reached through a new v2 profile type and v2 batch entry
  points in C.** `cyrinx_profile_v2_t`, `cyrinx_batch_encode_v2` and
  `cyrinx_batch_decode_v2` sit beside the existing ones. Profiles 1 to 5,
  their waveforms and digests, and every existing function are unchanged;
  an existing caller still sees five profiles. The entry above adds them to
  the Swift `BatchPHY` and the Kotlin probe.
  [docs/SCRAMBLER_PLAN.md](docs/SCRAMBLER_PLAN.md) records the design, its
  approval and what remains.
- **The Python reference modem has the same scrambler, and the two agree.**
  A new golden case, a four-block frame with a sparse payload, is made by
  the Python modem; the C core reproduces its waveform within the golden
  tolerance and decodes its audio on both FFT backends. Before the clip the
  scrambled frame's peak-to-RMS ratio is 4.0, against 23.7 for the same
  payload unscrambled.

## Unreleased — conformance: full result records, sanitizers, negative controls

- **Every binding now reports the whole decode result**, and the replay
  runner compares it field by field: status, identity, decisions and counts
  exactly, and the EVM and pilot residuals against a tolerance declared per
  fixture. Thirteen fixtures give 117 cross-binding outcomes on a Mac and two
  phones, plus the two research outcomes.
- **The C core runs under AddressSanitizer and UndefinedBehaviorSanitizer** on
  every fixture. Neither reported anything.
- **Generated faults**: a truncated capture is rejected by every binding with
  the same status; a not-a-number sample and an overdriven capture are counted
  as evidence; and a capture that starts too late to hold its frame fails to
  decode, with every binding reporting the same failure evidence.
- **Negative controls**: changing a payload byte, a mask position, a count, an
  identity byte or a metric beyond its tolerance each fails the run and names
  the field. Partial work toward C3-08; see the status ledger in
  [docs/CYRINX_3_PLAN.md](docs/CYRINX_3_PLAN.md).

## Unreleased — 32-bit x86 supported by the C core

- **The Cyrinx 3 batch and profile structures now have one layout on every
  ABI.** The batch channel view was 28 bytes on 32-bit x86 and 32 everywhere
  else. Its first 64-bit member is now eight-byte aligned everywhere, its
  field offsets are asserted, and the core builds for arm64-v8a,
  armeabi-v7a, x86_64 and x86. Layout on the other three is unchanged. The
  2.x structures make no such promise and still differ on 32-bit x86
  ([NEGATIVE_FINDINGS entry 27](docs/NEGATIVE_FINDINGS.md)).
- **The decoder runs correctly as a 32-bit x86 program.** Built in a 32-bit
  x86 Linux container with the Android x86 ABI's floating-point settings, it
  gives the same identity, receiver decision, mask and payload bytes as the
  macOS arm64 build on the five checkout replay fixtures
  (`scripts/check-x86-32.py`). The Android runtime on 32-bit x86 is untested.

## Unreleased — layout checked on four Android ABIs; released waveforms pinned

- **The C structures' layout assertions now compile for arm64-v8a,
  armeabi-v7a, x86_64 and x86** (`.venv/bin/python scripts/check-abi-layout.py`). They hold
  on the first three. At the time 32-bit x86 was refused at compile time:
  the batch channel view was 28 bytes there, not 32
  ([NEGATIVE_FINDINGS entry 27](docs/NEGATIVE_FINDINGS.md)). The entry above
  fixes it.
- **Each released profile's transmitted waveform is pinned by digest**
  (`Tests/CyrinxTests/ReleasedWaveformTests.swift`), so a change to shared
  modulation code cannot alter a released sound unnoticed.
- **A generated capture ending inside the frame now reaches the decode-failure
  path** in the Swift tests, on every registered profile.
- **The whole test suite runs clean under AddressSanitizer and
  ThreadSanitizer** (`./scripts/test-sanitizers.sh`): 108 XCTest cases and
  38 Swift Testing tests, with the C core instrumented, and no report from
  either. The script first proves each sanitizer catches a known defect.

## Unreleased — why sparse payloads fail; scrambler plan

- **The zero-payload failure is the transmitter's amplitude clip.** An
  all-zero fill puts about 95% of data bins on one constellation point, the
  peak-to-RMS ratio rises from about 4.6 to 26 to 28, and the 3.3-sigma clip
  removes the peaks. With the clip off every tested pattern recovers every
  block on all five profiles. An all-0xff frame fails on profiles 3 to 5 as
  zeros do. Reproduction: `scratch/garage/zero_payload_mechanism.py`;
  [NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md).
- **A scrambler was planned.** [docs/SCRAMBLER_PLAN.md](docs/SCRAMBLER_PLAN.md)
  proposed scrambled profiles under new IDs beside the existing five. The
  entry at the top records what has since been built.

## Unreleased — research: acknowledged acoustic file transfers

- **Acknowledged acoustic file transfers, bench-coordinated.** A Mac delivered
  a 64 KiB file to a Pixel 7a and a Moto G (2026) with the file data and the
  acknowledgments both sent as sound, USB scheduling the turns, and the
  handset SHA-256 checked. Sending up to four frames per acknowledgment was
  faster than one in both run orders on both phones (Pixel 4.17 to 8.23 kbps,
  Moto 2.17 to 3.64 kbps in the repeat). Two observations per phone at each
  of those two settings, host load uncontrolled. Record:
  [docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md](docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md).
- **Whitening a sparse payload restored recovery over the air on one phone.**
  In one six-frame broadcast a Moto G (2026) recovered both 128-byte records
  after a reversible XOR mask and neither plain record; a Pixel 7a recovered
  both either way. Same record.

## Unreleased — Swift batch binding candidate and cross-binding replay

- **`BatchPHY`, an experimental Swift binding to the C batch contract**, with a
  migration example in [docs/BATCH_PHY.md](docs/BATCH_PHY.md). It is a
  candidate for plan item C3-06 whose merge gate remains open.
- **Cross-binding replay.** Nine fixtures give the same ordered block mask,
  receiver selection and payload bytes through direct C, Swift and Kotlin/JNI
  on both FFT backends. CI runs the digital subset and a reversed-mask
  negative control. Partial work toward C3-07 and C3-08; see the status ledger
  in [docs/CYRINX_3_PLAN.md](docs/CYRINX_3_PLAN.md).
- **Negative finding: sparse, zero-padded payloads did not decode.** With no
  scrambler in the codec, an all-zero frame and a 128-byte record followed by
  zeros recovered no blocks in digital loopback on all five registered profiles
  ([NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md)). `BatchPHY.encode`
  rejects a short payload; the C entry point still zero-pads. No scrambler
  has been built.

## Unreleased — local gates run on the current toolchain; simulator plan

- **Swift Format advanced to 604.0.0.** The tree needed no reformatting under
  the new version.
- **API inventory checker no longer depends on a build engine's private
  file.** Swift 6.4's default build engine does not write the
  `description.json` the checker read its compiler flags from, so it now
  extracts the Swift surface with `swift package dump-symbol-graph`. The
  inventory is regenerated on Swift 6.4.2: 808 symbols as before, nine
  declarations respelled by the compiler (nested types no longer qualified
  with `BulkPHY.`), no API change.
- Capture tools pull raw phone recordings into the retained directory instead
  of the checkout.
- Recorded that microphone choice depends on phone orientation and must come
  from listening to every microphone (roadmap rank 9, live record section 3),
  with the phone's own description of which channel is which.
- Roadmap entry and a first plan for a measured-channel replay simulator.
  Nothing built.

## Unreleased — research: live two-microphone link, ranging, speaker matrix

- Live at 2.5 ft with the research receiver: combining the phone's two
  microphones carried 39.0 kbps Mac → Pixel (867 of 870 blocks, five runs);
  one microphone carried 17.5 kbps down and 12.6 kbps up. One desk position,
  two-frame bursts, decoded on the Mac
  ([record](docs/research/live-two-microphone-link-and-ranging-2026-11-10.md)).
- Added two-way acoustic ranging and a per-speaker path-matrix measurement
  under `scratch/garage/`.
- `ladder.py --speakers` compares arrangements of the Mac's two speakers. In
  this placement the right speaker alone decoded more blocks than both playing
  the same signal in all twelve paired runs on marginal cells.
- Fixed the Android HIL `playrec_pcm` command, which rejected a static output
  track before its buffer was written and so never ran.

## Unreleased — research: pilot timing fit and blind clock correction

- Offline replay of the retained 2.5 ft captures found that the decoder's
  per-symbol pilot timing fit loses whole frames on wide, long symbols, in
  white-noise simulation as well as on hardware captures. A research build
  (`scratch/garage/clock_offset.c`) adds a coherent fit and a receiver that
  estimates and removes the clock offset from each frame's training symbols.
  With both, ten of the eleven five-times-repeated cells of that session decode
  all or all but one block with nothing hinted; the eleventh decodes 314 of 350. Replay of one desk session, not a live
  link ([record](docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md)).
- The shipped decoder is unchanged in behaviour: its two pilot-fit call sites
  now go through a macro that defaults to the existing fit.

## Unreleased — audit fixes: BPSK mapping, chirp search cost, Android X25519

- Fixed the Python reference modem's BPSK mapping (`uint8` wraparound under
  NumPy 2 sent a 1 bit as +255). This was the whole of the "1-bit bins are
  broken" failure in issue #4; Negative Finding 12 is corrected. Digital
  loopback only; BPSK is unmeasured over the air.
- The C coarse chirp search now uses block FFT cross-correlation and then
  evaluates the few candidate lags exactly, so it returns the same lag as the
  direct loop it replaces. On an Apple M4, searching 10 s of 48 kHz audio fell
  from about 1,069 ms to about 7 ms. Not measured on a phone.
- Fixed the Android HIL `X25519`: the ladder used the wrong term with the
  curve constant, so it never produced RFC 7748 output and could not have
  agreed a key with the Apple side; it also threw on the all-zero private key
  the config holds when the envelope is off. It now passes the RFC 7748
  vectors. The envelope remains an unreviewed, off-by-default prototype.

## Unreleased — C3-03..05 reconstruction: versioned ABI, profile registry, batch contract

- Reconstructed the rejected `c3-02-05-batch-demod` branch work fresh against
  the reviewed contracts ([docs/reviews/C3_03_05_RECONSTRUCTION.md](docs/reviews/C3_03_05_RECONSTRUCTION.md)):
  a fixed-width versioned ABI base (`cyrinx_base.h`), a profile registry with
  SHA-256 wire identity over a domain-separated canonical serialization
  proved against a checked-in JSON source (`cyrinx_profiles.h`), and a batch
  capture contract with explicit strided channel views and caller-provided
  block validity (`cyrinx_batch.h`). Digital loopback and boundary coverage
  only; no OTA, streaming, or on-device claims. The new C surface is
  classified `experimental` in the API inventory until the C3-05 review
  freezes the v1 layouts.

## Unreleased — documentation and claim-boundary corrections

- Replaced the unqualified C-ABI stability claim with the actual boundary: a
  public 2.x API, a versioned receiver contract, and an active ABI migration.
- Quarantined the optional Apple/Android HIL crypto envelope as an unaudited
  interoperability prototype. The implementation record now identifies the
  custom SHA-256 XOR stream, eight-byte sequence, eight-byte truncated HMAC,
  unauthenticated key exchange, and missing receive-side replay protection.
- Classified the headline Cyrinx 2 measurements as integrity-record evidence,
  not public replay, because the full raw captures, manifests, and frozen
  binaries are absent from the checkout. New comparative headline claims now
  require their replay bundle and command in the same change.
- Updated the Cyrinx 3 status ledger and research roadmap so branch-only work,
  simulator-only chat, stopped Rank 8 spikes, and the non-identifiable Rank 11
  audit are not presented as merged or active capabilities.
- Marked `walkthrough.md` as a historical legacy-HIL narrative and removed its
  current-product wording.
- Added a mechanical claims gate to prevent recurrence of the corrected
  compatibility, security, and legacy-HIL phrases.

## v2.0.0 — 2026-07-17 — Cyrinx 2.0 Pixel receiver and goodput campaign

- **Swift Format advanced to 603.0.0.** The strict `Sources`/`Tests` formatter
  pass remains clean under the current release. The repository keeps an exact
  formatter version because formatter output is not stable across releases; the
  pin is advanced deliberately rather than retaining 602.0.0 as a compatibility
  dependency.
- **The separate Cyrinx 2.0 follow-on whitepaper is published in-tree.** The
  11-page source/PDF records the 65.875 kbps same-schedule flagship, failed
  reliability gate, +347-block same-capture receiver replay, separately classed
  69.652 kbps zero-gap result, rejected branches, calibration limitations,
  ultrasonic asymmetry, implementation drift, and evidence-availability gap.
  The Cyrinx 1.0 paper remains a separate historical record.
- **Cyrinx 2.0 reached 65.875 kbps in the accepted Pixel schedule class.**
  The prospective Mac-to-Pixel campaign used five 64-symbol frames with four
  250 ms gaps, CP 96, pilot spacing 16, 64-QAM rate 2/3, 48 kHz stereo
  `UNPROCESSED` capture, Mac volume 50%, and waveform peak 0.18. All 16 runs
  completed; the candidate won 8/8 pairs (`p = 1/256`) and recovered
  4,215/4,280 ordered byte-identical blocks (98.481%). The paired 16-QAM
  control recovered 2,999/3,000 (99.967%), so the predeclared
  baseline-equivalent resilience gate failed. The result is 1.801× the
  accepted 36.571 kbps number, not almost tripled.
- **A separate zero-gap profile measured 69.652 kbps mean.** CP 96, pilot
  spacing 64, 64-QAM rate 2/3, and 96-symbol frames recovered 6,129/6,760
  blocks (90.666%), range 65.731–72.641 kbps, gross mean 68.636 kbps. The
  paired baseline recovered 4,509/4,520 (99.757%); all 16 runs completed and
  the candidate again won 8/8 (`p = 1/256`), but the resilience gate failed.
  This `five-frame-ota-sr48000-gap0-samples` class is not directly equivalent
  to the accepted 250 ms-gap schedule. Its mean is 1.9045×, or 90.45% above,
  36.571 kbps. Evidence: plan SHA-256 `8e5f1062dcccc42bbfac866a8659bf8d1884dd54bb054a9f42d944a1919e966b`,
  completed manifest SHA-256 `9846a33717c18e457169578217dbbdabe740eaa26c09965cb24ce128c9d1e462`,
  frozen decoder SHA-256 `c6e4e5adc0865a379dc036c549cef4cd91528152ffffa66ee2fdf9be47580956`.
- **The C receiver gained frequency-local known-pilot LLR reliability.** After
  affine pilot phase correction, an endpoint-replicated 11-pilot boxcar is
  linearly interpolated onto data bins and blended 25% global / 75% local with
  sync noise. Nonfinite observations become low-confidence erasures. A fixed
  72-byte receiver-contract ABI and deterministic edge/nonfinite tests pin the
  semantics for mono and MRC.
- **Fresh same-capture replay isolated the receiver contribution.** The local
  receiver recovered 4,215/4,280 candidate blocks versus 3,868/4,280 for the
  frozen global-only decoder: +347 blocks, all eight runs improved, none
  regressed. Payload bytes, CRC results, decoded bits, and Viterbi metrics are
  forbidden reliability inputs.
- **Pilot-only automatic diversity now ships in C.** Even pilot ordinals train
  the phase model; odd ordinals score primary versus MRC before demapping. The
  Pixel zero-gap confirmatory campaign selected MRC in 26/40 candidate frames
  and mic0 in 14/40, without payload or CRC leakage. Swift remains a thin C binding;
  Kotlin remains a legacy control decoder; Python is the research oracle and
  independent referee.
- **The campaign path was hardened before playback.** Dry and execute plans
  bind the target/APK/route/calibration, five Python implementation hashes,
  canonical C/KISS inputs, runtime receiver contract, behavioral challenges,
  integral-sample schedule, balanced order, and every planned failure slot.
  The decoder is built from retained source snapshots, content-addressed,
  read-only, and rehashed before/after playback. A separate comparator verifies
  capture/timing/payload identity for legacy/current replay.
- **Longer frames exposed a resilience limit rather than a free speedup.** A
  128-symbol zero-gap campaign reached 66.102 kbps but only 7,662/8,600 blocks
  (89.093%). Across separate sessions and configurations, that observed mean
  was only 0.34% above the fresh 64-symbol/250 ms-gap result; this is not a
  causal estimate of frame length or gap. Pilot residuals and CRC recovery
  degraded with session time while timing, capture level, and sync-derived SNR
  remained healthy. Naive fixed-comb pilot interpolation did not generalize to
  data bins, so a tracker was not shipped.
- **Additional full campaigns mapped the throughput/resilience frontier.**
  Pilot-16/64-symbol zero-gap measured 69.110 kbps at 97.009% block success;
  pilot-32 measured 68.960 kbps at 93.311%. A 600 Hz lower-band extension was
  rejected after its first predeclared screen recovered only 60/110 candidate
  blocks (39.948 kbps) versus a 77/77 baseline. Earlier CP 48, Pixel 64-QAM
  rate 3/4, and rate 5/6 screens also remained rejected.
- **Route-specific Swift factories replace a universal-fast-profile fiction.**
  `makeMotoG2026NearFieldHighGoodputProfile` pins the retained 46.915 kbps
  Moto CP240/p8/16-QAM/r3/4 geometry;
  `makePixel7aNearFieldFlagshipProfile` pins the schedule-comparable Pixel
  pilot-16/rate-2/3/64-symbol geometry, while
  `makePixel7aNearFieldPeakGoodputProfile` pins the separate zero-gap
  pilot-64/rate-2/3/96-symbol geometry. The old `makeCyrinx2Fast` spelling
  remains only as a deprecated evidence-limited CP96/rate-5/6 candidate. A
  recovered unversioned bench narrative reports 83.708 kbps, 5,356/5,360
  blocks, and a failed baseline-equivalent reliability gate, but the named
  ignored manifest and raw bundle are missing. It is recorded in the historical
  correction ledger, not promoted as a durable public benchmark. Inter-frame
  scheduling, automatic diversity input, and acoustic level qualification stay
  outside the PHY configuration.

## 2026-07-08

- **OTA re-validation of the diversity stack (A1 step 4) — the paper's
  robustness claims now demonstrated end-to-end in the live loop** (PR #52;
  docs/EXPERIMENTS.md 2026-07-06→08 table). Clean cell reproduced exactly
  (46.915 kbps post-sounding ordered PHY payload rate, 225/225, MRC never
  invoked — identical pre/post a Pixel OS
  update). Three defects invisible to digital calibration were found and
  fixed OTA: RS-floor false-erasure budget burn (first OTA contact decoded
  0/6 frames; errors-only decode now runs first → 9/9 at 138 bps, ×2.03 the
  June repetition floor); the floor gained a stereo tone-energy combining
  rung (non-coherent MRC analog, never worse than the best mic on all saved
  captures); and the sounder's single-mic EVM probe couldn't see MRC
  potential — it now probes library-MRC EVM (`via_mrc` tiers) with one 2×-CP
  retry before conceding to the floor. That retry was available but not
  invoked in the reverberant-overhang result:
  **11.366 kbps post-sounding QPSK PHY payload rate with 0/75 blocks decodable
  on either mic alone and 75/75
  MRC-rescued** (82× the floor it previously accepted). New diagnostic
  spike: `scratch/hw20k/mfsk_diag.py`.
- **swift-format gate green** (issue #25, PR #51): pinned 602.0.0, 890 → 0
  violations, 83/83 tests, formatting-only reformat.
- **Pre-public secret/PII sweep: CLEAR TO PUBLISH** (gitleaks + independent
  greps + per-blob strings over full history, all branches; only benign
  path-leak notes).
- **Whitepaper 25 → 26 pp:** §Robustness gains the OTA re-validation
  paragraph (the measured RS-floor number replaces "pending"; the live-loop
  MRC demonstration; the three digital-blind defects as a methods lesson).
  Site ladder/copy updated to match (138 bps floor, 75/75 MRC, 26 pp).
- **Site deployed to Cloudflare Pages** (`cyrinx.pages.dev`; custom-domain
  binding to cyrinx.org pending a dashboard action).

## 2026-07-02

- **Whitepaper revised (22 → 25 pp)** for flow, approachability, and the
  benchmark framing: restructured three-paragraph abstract; de-nested
  introduction; new frame-anatomy spectrogram figure generated from the
  reference modem (`scripts/gen-paper-figures.py`); "Building on this work"
  extension-points subsection; MRC-in-C-library and RS-floor results
  integrated with explicit measured-vs-digital labeling; and a new section
  "AI-Agent Development, and the Project as a Capabilities Benchmark" — a
  commit-trailer-documented era table (GPT-5.5 Feb–May: <0.3 kbps measured
  vs 20+ kbps claimed; Fable 5 Jun 9–10: 36.6/27.3 kbps; Opus 4.8 Jun
  10–12: 38.4 kbps payload-normalized historical console aggregate
  (historically reported as a 39.3 kbps coded-information rate) + robustness;
  Fable 5 Jul: library
  diversity + site), the verification-discipline analysis, five properties
  that make the task a hard-to-game agent benchmark, a scoring protocol
  (goodput delta + claims-integrity audit), and the honest limits of the
  n=1 comparison. Builds clean on BasicTeX via `lmodern`.
- **cyrinx.org website built** (Track C; deploy pending user auth on
  Cloudflare). Static, dependency-free single page in `site/`: the hero
  synthesizes a deterministic control-profile geometry illustration in-browser
  (chirp, guard, random-QPSK OFDM at 1.1–23 kHz and NFFT 2048/CP 768), renders
  its spectrogram on canvas, and plays it via WebAudio on click; it does not
  implement sync, pilots, payload mapping, FEC, or CRC. The interactive
  16-QAM/EVM constellation demonstrating the measured 64-QAM ceiling;
  graceful-degradation ladder; measured-results table with the honest goodput
  definition; prior-art section; whitepaper PDF. OpenGraph card generated
  from a real frame spectrogram (`scripts/gen-site-assets.py`); JSON-LD,
  sitemap, robots, cache/security headers. Rendering validated desktop +
  mobile via Chrome DevTools (clean console).
- **A2: two-mic MRC ported into the shipped C codec** (digital validation
  complete; OTA pending a bench). `cyrinx_bulk_demodulate2` implements
  per-subcarrier maximal-ratio combining exactly as the validated Python
  reference (`modem.demodulate_frame(rx2=...)`): identical payloads/block
  counts and EVM equal to 4 decimals on the same captures across the MCS/CP
  grid, including the null-fill rescue where mic0 alone decodes 0/N and MRC
  decodes N/N. Pinned by a new committed golden case (`qam16_r34_mrc`:
  complementary per-mic dead bands over distinct multipath, mic0-alone failure
  recorded in the manifest) on both KISS and vDSP FFT backends. Swift surface:
  `BulkPHY.decode(_:combining:)`. The adaptive loop's MRC escalation is now
  library-native end-to-end, and its per-rep accounting was fixed to
  per-block ordered verification (the old all-or-nothing payload check gave
  partial decodes zero credit). The single-mic path is bit-identical to
  before. 83/83 Swift tests + 23/23 Accelerate-backend tests green.

## 2026-07-01

- **A3 MFSK-floor FEC upgrade, digital complete** (OTA re-measurement pending
  a bench): Reed–Solomon RS(15,11) over GF(16) with detector-confidence
  erasures (`scratch/hw20k/rs16.py`) replaces the 3× repetition + majority
  vote in `mfsk.py`. One RS code symbol = one nibble = one 16-FSK tone
  decision; codewords block-interleaved across OTA symbols. **×2.06 net rate
  at the same symbol duration** (32 B frames: 68 → 138 bps by the airtime
  formula) and **more robust at the low-SNR edge**, not less (40 ms reverb,
  20 trials: at −3 dB SNR repetition decoded 5/20, RS 18/20 — the erasure
  flags exploit confidence the majority vote discarded). The whitepaper's
  measured 68 bps floor figure describes the repetition implementation.
- **A1 auto-MRC, digital steps complete** (steps 1–3 + 5 of
  [docs/A1_AUTO_MRC.md](docs/A1_AUTO_MRC.md)):
  - `scratch/hw20k/xcompat_validate.py` **proved the cross-compat hypothesis**:
    frames encoded by the library C codec decode through the Python reference
    RX (`modem.demodulate_frame`), mono and two-mic MRC, across the full
    MCS/CP grid the adaptive loop emits — including the null-fill case
    (complementary per-mic spectral notches: mic0 alone 0/N blocks, MRC N/N).
  - `clib.modem_cfg_from_clib()` bridges clib Cfg → `modem.Config` with a
    geometry-parity assertion between the two implementations.
  - `adaptive.py` coherent decode now escalates **clib-first → two-mic MRC**
    when the library single-mic decode is imperfect, with per-rep provenance
    (`clib_verified`, `mrc_rescued_blocks`, `decode_path`) in the JSONL;
    goodput accounting unchanged. Covered by a new offline
    `adaptive.py selftest`.
  - Remaining for A1: step 4, OTA re-validation across the orientation set
    (needs a bench).
- **PR #43 merged:** A1 auto-MRC execution plan recorded as
  [docs/A1_AUTO_MRC.md](docs/A1_AUTO_MRC.md) (docs only; implementation pending).
- **Environment reproduced on a second Mac (M1 Max MacBook Pro):** full Swift
  suite (80/80) and all `scratch/hw20k` offline selftests + the clib digital
  loopback pass. All prior *measured OTA numbers* remain M4-MacBook-Pro-specific;
  bench gain-staging constants do not transfer across Macs.
- Docs consolidated: `CHANGELOG.md` added; `ROADMAP.md` rewritten as the single
  forward-looking plan; `docs/NEXT_SESSION.md` folded into the two and removed.

## 2026-06-12 — Robustness/diversity layer, validated over the air

The link now degrades gracefully across placements — measured
**46.915 kbps post-sounding PHY payload rate (clean) → 11.366 kbps
post-sounding PHY payload rate (reverberant, rescued) → 68 bps (shadowed) →
never zero** where a naive receiver collapsed. A separate 5.154 kbps MRC probe
had CRC-only validation and no retained byte oracle; it was not a closed-loop
rung. Whitepaper folded it all in (22 pp). PRs #38–#42.

- **EVM-probe sounder** replaces repeated-pilot SNR estimation for MCS selection
  (fixes the systematic under-call; see EXPERIMENTS.md finding 3).
- **Distance sweep finding:** mic-position-over-keyboard, *not* distance, is the
  dominant axis on this bench; the best cell contributed to the historical
  38.4 kbps payload-normalized console aggregate.
- **Non-coherent MFSK floor modem** (`mfsk.py`): 68 bps floor that decodes at
  delay spreads where coherent CP-OFDM fails outright.
- **Decode-based mic selection + adaptive cyclic prefix** rescue reverberant
  high-SNR cells (RMS-loudness mic selection was picking the wrong mic).
- **Two-mic maximal-ratio combining validated OTA** (ROADMAP #15 at the time):
  combining beats selection; at `edge_below_laptop` MRC decoded 8/11 blocks
  where *each mic alone decoded 0/11* (`scratch/hw20k/mrc_validate.py`).
- Known gap at close: the robustness layer lives in the Python reference /
  bench loop, not yet in the shipped C codec (tracked as Track A in ROADMAP.md).

## 2026-06-11 — Library-native OTA exceeds the harness headline

First live bench session with the experiment harness (PRs #36–#37,
docs/EXPERIMENTS.md).

- **38.400 kbps payload-normalized library-native OTA aggregate** (16-QAM r¾;
  contemporaneous console output reported 375/375 across five independent
  one-frame trials):
  the shipped C codec (`libcyrinxbulk`) decoding over the air, exceeding the
  36.6 kbps Python-harness headline and retiring the paper's earlier
  "library only hit 12.8 kbps OTA" caveat.
  Earlier project material labeled this 39.3 kbps by counting CRC and fill in
  the numerator. Conditional on the console aggregate, five times 19,200
  payload bytes over five times 4 s is 38.400 kbps under the current metric.
  No matching machine-readable run record or raw capture was retained; the
  tracked 150/150 env-sweep row is a different run.
- **64-QAM r3/4 ceiling in this June cell:** 64-QAM r3/4 decoded 0/339 at
  EVM 0.173 despite 52 dB raw channel SNR — that profile was bounded by the
  effective-SINR/EVM floor (~15 dB), not raw channel SNR. This was not a
  universal constellation limit: the later Pixel Cyrinx 2.0 rate-2/3 profile
  closed at high goodput, with a measured resilience tradeoff.
- Adaptive-sounder repeated-pilot SNR estimation shown unreliable for MCS
  selection (pessimistic); led to the EVM-probe sounder (2026-06-12).
- Measured channel-response figure grid + whitepaper revision (19 → 21 pp).

## 2026-06-10 — Portable-C port, iOS parity, publication groundwork

The publication effort's Phase 0/1 (PRs #23–#34) plus the iOS HIL merge.

- **Portable C bulk-PHY codec** (`cyrinx_bulk`: DetRng, CRC-32, K=7
  convolutional FEC + puncturing, Gray QAM, OFDM over vendored KISS FFT behind
  the `cyrinx_fft` plan interface, soft Viterbi) — TX *and* RX — validated
  bit-exact / float-tolerant against committed golden vectors; Swift `BulkPHY`
  binding round-trips in pure Swift. vDSP/Accelerate FFT backend behind the same
  interface, validated against the same vectors.
- **First library-native OTA result:** 12.8 kbps QPSK r½, byte-verified, via
  `libcyrinxbulk` + `clib.py` (coupling-limited, not codec-limited — superseded
  2026-06-11).
- **iPhone 17 Pro Max parity** (docs/IOS_HIL.md): **36.57 kbps Mac→iPhone**
  (decoded on-device by `BulkDemod.swift`, bit-compatible with the Python
  reference) and **16.87 kbps iPhone→Mac** (iPhone speaker is band-limited to
  ≈11 kHz usable coherent band). `devicectl`-based device control (the iOS
  analog of `adb am`).
- **Ultrasonic-band investigation** (docs/ULTRASONIC_BAND.md): inaudible 96 kHz
  variant; iPhone speaker found phase-incoherent in the ultrasonic band.
- Repositioning-guidance API; crypto cost/security tradeoff analysis
  (docs/CRYPTO_TRADEOFF.md); adaptive sounder + MCS ladder (first iteration).
- **docs/NEGATIVE_FINDINGS.md** established: durable record of dead ends and
  disproved hypotheses.
- First whitepaper draft merged (17 pp).

## 2026-06-09 — Measured wideband bulk PHY (the headline result)

Merge of `acoustic-20kbps` (docs/ACOUSTIC_BULK_PHY.md).

- **36.6 kbps Mac→Pixel 7a** (decoded on-device by `BulkDemod.kt`) and
  **27.3 kbps Pixel→Mac**, historical expected-set byte-verified over-the-air
  metrics on a MacBook Pro M4, audible band, palm-rest geometry. The verifier
  did not retain decoded-record uniqueness, strict stream order, or scheduled
  slot attribution.
- Four physical-layer defects diagnosed and cataloged; diagnostic methodology
  and platform gotchas written up.
- README reframed as a research prototype with explicit originality and
  limitations sections; PRD-vs-as-built analysis (docs/PRD_VS_AS_BUILT.md).
- External project review recorded; its priorities drove the June work (see the
  review-feedback appendix in ROADMAP.md for per-item status).

## 2026-05-22 → 2026-05-24 — Handshake & sensing experiments

- 2×2 MIMO acoustic handshake experiment, channel-capacity broadcast, THD
  characterization.
- 10-byte capabilities handshake; transducer-calibration EQ curves; programmatic
  acoustic gain staging.
- Dynamic background room-tone noise notcher; closed-loop handshake.
- Curve25519 ECDH key exchange + CTR/HMAC envelope (experimental, unaudited —
  see SECURITY.md).
  - Correction (2026-08-27): the implementation uses a custom SHA-256-derived
    XOR stream and truncated HMAC, not a standard CTR construction.

## 2026-02-12 → 2026-05-08 — Ultrasonic transport stack (original strand)

- C core (`CCyrinx`) with stable ABI + Swift wrapper; bit-packed frame codec
  (CRC16/CRC32C), fragmentation/reassembly; half-duplex ping-pong MAC with ACK +
  selective retransmission; ARC gear state machine; stream-multiplexed transport
  API; in-memory linked transport for deterministic tests.
  - Correction (2026-08-27): this historical bullet overstated the boundary.
    The repository has a public 2.x API and versioned receiver contract, but the
    general ABI was not frozen.
- Apple audio scaffolds (RemoteIO iOS / AVAudioEngine macOS); Android HIL app
  with ADB automation; raw tone codecs (OOK/nibble/DTMF/Morse); vDSP OFDM-QPSK
  and D-CSS modulators; acoustic PHY bridge with dual-ZC sync.
- Net result: functional but slow as measured — **<0.3 kbps OTA** in the
  18.5–23.5 kHz band. This ceiling motivated the audible-band bulk PHY.

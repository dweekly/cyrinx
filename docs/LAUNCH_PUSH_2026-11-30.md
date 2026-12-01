# Launch push, 2026-11-30: twelve hours toward Cyrinx 3.0

## In plain English

On 2026-11-30 David asked for twelve hours of uninterrupted work on getting
Cyrinx 3.0 ready for launch. This is the plan for that session: what gets built,
in what order, how each piece is checked, and what is deliberately left alone.
It does not replace [CYRINX_3_PLAN.md](CYRINX_3_PLAN.md), which still defines
the 35 steps and what "done" means for each. It chooses which of them to push
on now. Nothing here is finished work; progress is recorded at the bottom as it
lands.

## Why

Two facts set the order.

1. **No registered profile has decoded across desk air.** On 2026-11-30
   two-way acoustic ranging put the Moto G about 20 cm from the Mac and the
   Pixel 7a about 63 cm on one microphone. At those placements registered
   profile 2 and its scrambled twin, profile 7, recovered no valid block on
   either phone, and the cause was not isolated
   ([NEGATIVE_FINDINGS entry 28](NEGATIVE_FINDINGS.md)). The other registered
   profiles were not sent that day. The same evening, at the same placements,
   research settings with a much longer guard between symbols did decode: on
   the Moto G with the shipped decoder, which on the Pixel 7a recovered no
   block of any of the six settings. The research decoder, with clock
   correction and the coherent pilot fit, recovered every block of five of the
   six on the Pixel 7a when it combined the two microphones (82 of 96 on the
   64-QAM setting); on one microphone it recovered some frames whole and
   others in part or not at all, for example 35 of 42 blocks of the QPSK
   setting with an 85 ms guard (ladder archives `ladder-moto-20cm-20261130-down-*`
   and `ladder-pixel-63cm-20261130-down-*`). That research decoder already
   exists in C, in `scratch/garage/clock_offset.c`, built beside the codec; it
   is not in the shipping batch path, and no long-guard geometry is a
   registered profile. An SDK whose shipping core cannot carry data across a
   desk is not launchable, whatever else is built on it.
2. **Steps C3-09 to C3-27 have no independently gated implementation**, and
   most of them are software that needs no bench: the streaming receiver and
   transmitter, the control bearer, the simulator, the session engine, the
   bindings. The chat contract and the two offline chat apps (C3-28 to C3-30)
   are merged; what they lack is the live transport.

A different plan would serve as well if it got a message from one device to
another, on-device, across desk air, through the C core and its bindings, with
tests that fail when that breaks.

## Stage

Product: the repository has public releases. Worktree and PR per change, Codex
review before merge, merge commits.

## Workstreams

Each has a short name used everywhere in this session.

| Name | Plan step | What it delivers |
|---|---|---|
| **Air Link** | Roadmap Rank 1 and 2; continued-improvements item 2 | The research C decoder's coherent pilot timing fit and blind clock-offset correction moved from `scratch/garage/clock_offset.c` into the shipping batch path, and registered long-guard profiles, decoded by the batch receiver from both phones where they lie. |
| **Stream In** | C3-09 | A bounded streaming receiver in C whose results equal the batch decoder's under any chunking. |
| **Stream Out** | C3-10 | A queued streaming transmitter in C whose rendered audio equals the batch waveform under any render size. |
| **Conformance Close** | C3-08, C3-07 | The remaining fault classes, planar layout, a replay per registered profile, Swift ThreadSanitizer coverage of the binding, provenance records, a versioned report schema and a committed report; the test JNI binding's own surface and error tests. |
| **Machine Gates** | C3-02 | CI on the trogdor runner running the deterministic gates on every PR. |
| **Control Bearer** | C3-11, C3-12 | One bootstrap bearer chosen by a bounded comparison and implemented in the C streaming contexts. |
| **Fault Simulator** | C3-13 | Injected clocks and virtual PCM links with seeded faults. |
| **Session Engine** | C3-17 to C3-19 | The serialized C session reducer, discovery and role election, manual-profile messages. C3-19's physical demonstration stays open: it depends on C3-16, which needs an Apple mobile target. |
| **Device Audio** | C3-14, C3-15 | Apple and Android PCM adapters feeding the C streaming contexts. |

First wave, in parallel: Air Link, Stream In, Stream Out, Conformance Close,
Machine Gates. Second wave as each dependency merges: Control Bearer, Fault
Simulator, Device Audio, then Session Engine. Only one workstream at a time
uses the Mac's speakers and the phones.

## Graduation gates

Commands that pass or fail. A workstream is not reported as landed until its
gate has run.

- **Every merge:** `./scripts/check.sh` and `./scripts/test-research.sh` pass;
  `./scripts/test-sanitizers.sh` passes for changes under `Sources/CCyrinx`;
  `.venv/bin/python scripts/check-batch-replay.py --android SERIAL_A --android SERIAL_B`
  passes with the two phones' serials;
  the five released waveforms are unchanged (`ReleasedWaveformTests`).
- **Air Link:** an over-the-air screen modelled on
  `scratch/garage/scrambler_air_screen.py`, using a newly registered
  long-guard profile through `cyrinx_batch_decode_v2` only, reports every dense
  control decoded in full and both records recovered on both phones at their
  measured ranges; the captures are committed or content-addressed as replay
  fixtures and decode identically through C, Swift and Kotlin/JNI.
- **Stream In:** the C3-09 merge gate of [CYRINX_3_PLAN.md](CYRINX_3_PLAN.md)
  in full, with the batch-equivalence matrix of
  [C3_08_10_GATE_SPEC.md](C3_08_10_GATE_SPEC.md) at the pull-request tier. That
  includes the 1,000-frame replay with bounded memory and streaming
  demodulation at no less than 4x real time on both the Mac and the Pixel 7a,
  with CPU and allocation traces kept. The Moto G is measured as well, as
  additional evidence. Code may merge behind an experimental label before the
  on-device number exists; the step is not recorded as passed, and Control
  Bearer and Fault Simulator do not start, until it does.
- **Stream Out:** the C3-10 merge gate in full, with the waveform-equivalence
  matrix at the pull-request tier, the queue and cancellation tests, and
  rendering inside the same 4x budget on the Mac and the Pixel 7a.
- **Conformance Close:** `./scripts/test-sanitizers.sh` passes, including the
  Swift binding under ThreadSanitizer, whatever files the change touches.
- **Machine Gates:** a pull request with a deliberately failing test is red on
  the trogdor runner and the same pull request without it is green.
- **End of session, a smoke test and not a plan gate:** a message sent from
  the Mac is received on a phone, and one from a phone on the Mac, encoded and
  decoded on-device through the C streaming contexts, across the measured desk
  distance. It closes no numbered step: C3-16 and C3-19 need an Apple mobile
  target as well. If the session ends short of this, the progress section says
  exactly where it stopped.

## Departures from the existing plan, and who decided them

These are an agent's decisions for this session (2026-11-30), not yet confirmed
by David. Each is cheap to reverse.

- **Stream In and Stream Out start before every C3-08 promotion item is
  closed.** The gate specification says they do not. The C3-08 items still
  open (fault classes, planar layout, per-profile replays, Swift
  ThreadSanitizer coverage, provenance, the report schema) add checks around
  the batch contract and do not change the contract the streaming work builds
  on, and David's standing guidance is to prefer
  landing changes over queueing them behind approvals where recovery is a
  revert. The C3-08 items are still closed in this session.
- **Air Link is pulled ahead of the plan's order.** The plan treats off-contact
  operation as research outside 3.0. Reason 1 above is why it is not.
- **The numeric limits the gate specification leaves open** (receiver history,
  queue sizes, callback buffer) are set by the implementing pull request from
  measurement and recorded there.

## Out of scope for this session

- Tagging, publishing or announcing a release, making the repository's
  visibility change, or anything else outward-facing. David decides those.
- The held-out qualification campaign (C3-33, C3-34) and any change of a
  profile's classification to qualified.
- Work that needs hands at the bench: moving the phones, an Apple mobile
  target, tape-measured distances.
- Authentication, MIMO, ultrasonic and pleasant-audible modes (Ranks 9 to 15).
- Fixing the repository's document index (`orphan-audit` reports 28 orphaned
  and 40 malformed entries); recorded for the roadmap.

## Questions for David

None block the session. Recorded here for his return:

1. Is "ready for launch" the whole of C3-01 to C3-35, or a first release that
   carries messages across a desk on Mac and Android with the qualification
   campaign following it? This session works toward the second and keeps the
   first's gates intact.
2. Should the Stream In and Stream Out departure above stand?

## Progress

As of 2026-12-01 02:45 PST. "Parked" means not merged and waiting on a decision below.
It does not mean the workstream's gate passed. The previous version of
this section was stamped 00:45 and was written at 00:36.

**On `main`:**

- **Air Link.** The clock-corrected receiver (PR #132) and desk profiles 11
  to 15 (PR #137). The over-the-air screen passed on 2026-12-01: profiles 11,
  12 and 13 through `cyrinx_batch_decode_v2` decoded every dense control in
  full and recovered both records on both phones (one block of 42 lost in one
  Pixel 7a record frame). The rest of the workstream's gate is open: those
  captures are not yet replay fixtures decoded identically through C, Swift
  and Kotlin/JNI; the cross-binding fixture of profile 13 is generated. The
  screen's script and the doc are parked in PR #147; the results are in a
  comment there.
- **Stream Out.** The transmitter's C code (PR #127).
- **Session Engine.** The reducer and its tests (PRs #139, #149); hardening
  of discovery against an unauthenticated flood is in progress.
- **Control Bearer in C.** The Reed-Solomon codec and the encoder (PRs #141,
  #146); the streaming receiver is in review (PR #148).
- **Bench record.** [desk-distance-2026-11-30.md](research/desk-distance-2026-11-30.md)
  (PR #144).

**Parked:** Stream Out's remaining tests (#134); Stream In (#135, #136);
Conformance Close (#125, #133, which passed on both phones); Control Bearer's
comparison (#131, #130); Machine Gates (#129); Air Link's doc and script
(#147).

**Stacked on parked work, drafts:** Device Audio for Apple (#140) and Android
(#142). **In progress:** Measurements in C (#145, #150), and Live Link, which
connects the session engine to the streaming audio.

**The end-of-session smoke test passed in part.** On the branch
`integration/launch-push`, which combined the streaming receiver, the desk
profiles and the Apple and Android audio adapters with `main` for this test,
frames crossed the desk in both directions with each end encoding or decoding
on-device through the C streaming contexts. Those were test frames. A message
through the session engine has not crossed yet; Live Link is that step.

**Throughput gates, measured on the integration branch, file-fed:** streaming
demodulation of profile 12 runs at 24.8 to 28.7 times real time on the Pixel
7a and 13.8 to 16.6 on the Moto G, against the gate's 4. The CPU and
allocation traces the gate also asks for were not kept, and rendering cost
was measured on the Mac only, so neither C3-09's nor C3-10's gate is recorded
as passed.

### Decisions waiting on David

On six branches the review tool escalated and will not review again until a
decision is recorded with `codex-review --decided`: PRs #134, #135, #129,
#125, #131 and #147. Three others have no lock of their own and wait on the
PR they are stacked on: #136 on #135, #133 on #125, and #130 on #131. Item 7
is a question with no branch.

1. **PR #134, transmitter tests.** The second review round found seven defects
   in the tests, none in the transmitter, and recommended keeping the tests.
   All seven are fixed on the branch. Keep them?
2. **PR #135, streaming receiver.** How a restarted transmission is told from
   a room echo. The reviewer reproduced a missed restart and an echo counted
   as a frame. Its recommendation, which the branch now implements as an
   agent's choice not yet confirmed: accept a second frame only on independent
   sync or decode evidence. The alternative is an explicit restart signal from
   the transmitter.
3. **PR #129, CI on trogdor.** The repository is public, and a self-hosted
   runner registered to it serves any workflow that names its labels,
   including one added by a fork's pull request. Options: register it and
   require approval for outside collaborators' pull requests; use GitHub's
   hosted runners; or register the runner to a private repository that checks
   out this one's branches. Registration also needs `sudo` on trogdor, which a
   session does not have; the commands are in the PR body.
4. **PRs #125 and #133, conformance.** The third review round on #125
   escalated at the round limit without faulting the approach; its two
   requested fixes are made. #133's own review returned no findings.
5. **PRs #131 and #130, control bearer comparison.** Merge as research that
   decides nothing beyond the preregistered rule, or require more first? By
   that rule the Reed-Solomon MFSK floor is selected because neither
   candidate met the bar.
6. **PR #147, desk profile doc and screen script.** The second round asked
   for narrower claims in the doc; the narrowing is made.
7. **A question the comparison could not ask.** Long-guard OFDM frames
   crossed the desk in both directions on 2026-12-01, where the MFSK floor
   failed phone to Mac in simulation on measured rooms. Should a short OFDM
   frame be considered as the control bearer? The comparison's rules forbade
   adding a candidate, so this is an agent's suggestion, not a finding.

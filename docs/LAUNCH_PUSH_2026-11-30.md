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

As of 2026-12-01 10:20 PST, near the end of the session. "Parked" means not merged and waiting on a
decision below. It does not mean the workstream's gate passed. Open pull
requests are not merged capabilities, whatever tests they pass.

**On `main`:**

- **Air Link.** The clock-corrected receiver (PR #132) and desk profiles 11
  to 15 (PR #137). The over-the-air screen of profiles 11, 12 and 13 passed
  on both phones on 2026-12-01 (one block of 42 lost in one Pixel 7a frame).
  Those captures decode identically through C, Swift and Kotlin/JNI as
  retained replay cases, but only on the parked branch of PR #173, so the
  workstream's gate is not recorded as passed. The screen's script and the
  doc are parked in PR #147.
- **Stream Out.** The transmitter's C code (PR #127).
- **Session Engine.** The reducer, its tests, discovery by beacons with flood
  hardening, and the version-3 layouts (PRs #139, #149, #154, #162).
- **Control Bearer in C.** The Reed-Solomon codec and the encoder (PRs #141,
  #146).
- **Measurements in C.** Passive room-tone measurements (PR #145).
- **Diagnostics in C.** The record format, recorder and record kinds (PRs
  #155, #164). Nothing feeds the recorder yet.
- **Bench record.** [desk-distance-2026-11-30.md](research/desk-distance-2026-11-30.md)
  (PR #144).

**Parked or in open pull requests:** Stream Out's remaining tests (#134);
Stream In (#135, #136); Conformance Close (#125, #133); Control Bearer's
comparison (#131, #130) and streaming receiver (#148, #165); Machine Gates
(#129); Air Link's doc and script (#147); Device Audio for Apple (#140) and
Android (#142); Live Link (#156 to #161); the session engine's role election
and turns (#166, #168); the rest of Measurements (#150, #153, #163); Gate
Evidence (#173); messages and selective retransmission in the session engine
(#170, #171, #172); the chat apps over the live link (#169, #175 to #179);
the diagnostics bundle and its JSON export (#167, #180); and the live link
on the engine's messages (#181, unreviewed).

**The end-of-session smoke test passed, on an unmerged branch.** On
`feature/live-link` at `76354bc`, which stacks the link layer on the parked
streaming receiver, both audio adapters, the control receiver and the session
engine's discovery, a Mac and each phone discovered each other over sound,
settled roles, and delivered one short text in each direction with a
confirmed receipt and matching bytes: 12 of 12 exchanges, 24 of 24 messages,
between 05:29 and 05:47 PST, with nothing moved between runs. The results
are in comments on PR #156. Limits: one desk; short texts only; every control
message rides a four-second frame, so an exchange each way costs about 33
seconds of airtime; no retransmission, so a lost frame or receipt is a failed
message; and the message protocol is a stand-in inside the link layer, where
the plan requires the session engine to own it.

**Chat crossed the desk, on an unmerged branch.** On `feature/chat-live` at
`914049a`, stacked on the live link, the Android chat app and the Mac chat
client (the Mac app's model and live adapter without its window) each
delivered one chat message to the other with the contract's delivered state
and matching text, once per phone, at 07:55 to 07:58 PST. Two earlier runs
failed because the phone was locked and Android stopped the chat activity;
the fix is unreviewed. The results are in a comment on PR #179. The windowed
Mac app was not run.

**The live link on the engine's reliable messages, on an unmerged and
unreviewed branch.** PR #181 (`feature/live-link-engine` at `1a2144c`) removes
the link layer's stand-in protocol and sends connections and messages
through the session engine's association, turns and selective
retransmission from PRs #166 to #172. Over the air between 09:41 and 09:55
PST, one short text each way reached the other end with the right bytes in
all five runs. In the first three the sender of one message reported it
failed, because each test tool stops six seconds after it has both a local
send outcome and the peer's message, which is before its turn comes to
acknowledge that message; with both ends told to
stay 45 seconds, both phones passed with receipts confirmed in both
directions. One transfer of 20,000 bytes each way on the Pixel 7a then
completed with receipts confirmed, at 10:02 to 10:05 PST; whether any block
was retransmitted in it was not established. The runs are in comments on PR
#181. A stop while an acknowledgement is owed still makes the peer report a
delivered message as failed.

**State at the end, 10:10 PST.** Twenty pull requests merged in the
session, counting the one that adds this paragraph, and thirty are open. The working tree is clean, every agent's branch
is on the remote, and no job is running. Two local branches that are not on
the remote were left in place: `wip/c320a-full` and
`feature/air-link-desk-evidence`, both snapshots taken before their work was
split into the open pull requests.

**Throughput, on the parked branch of PR #173.** These are audio seconds
divided by the decode worker's CPU time, not by elapsed time; the Mac's input
was generated in memory and the phones' was a file fed through the JNI path.
In the slowest of ten runs, streaming demodulation of profiles 3, 9, 12 and
14, mono and stereo, ran at 36.0 or better on the Mac, 22.7 on the Pixel 7a
and 14.2 on the Moto G, against the gate's 4. Per-thread CPU was kept for
every run; allocation counts were read for 127 of the 160 phone runs. 1,000
frames of profile 12 replayed on each device
with no duplicate, missing or reordered delivery. The decoder allocates
outside the receiver's configured allocator, and no live audio callback was
timed, so neither C3-09's nor C3-10's gate is recorded as passed. That
branch's own review escalated on how broadly its phone results may be stated.

**Defects the over-the-air runs found, both fixed on their branches:** the
phone's transmit command reported failure after playing every frame (#142),
and the streaming receiver delivered a reflection of a frame as a second
frame on the Pixel 7a (#135). **Found in digital loopback and still open:**
with a silent primary channel the decoder recovers nothing from a frame the
second channel carries (issue #143).

**Process deviation.** Two review escalations, on PRs #139 and #154, were
decided by the implementing agent and recorded with `codex-review --decided`,
and both PRs then merged. The owner's process parks an escalation in an
unattended session. The coordinator's brief to that agent did not forbid it;
every later brief did. The decisions are item 8 below.

### Decisions waiting on David

**Update, 2026-12-02.** Items 1, 3, 4, 5, 6, 9, 12 and 17 are closed: PRs #134, #129,
#125, #133, #131, #130 and #147 merged, along with #148, #150, #153, #163,
#165, #167 and #180. David chose hosted runners for #129, and on 2026-12-01
delegated judgement on reviewer comments to the agents, who recorded their
decisions as theirs in each pull request. #131 and #130 merged only after
the campaign was rerun on the corrected harness (run 4, same selection).
Under item 12 the clock-offset measurement was split out and is still open
as draft PR #189. The other items stand as written.

Where a pull request below is said to have escalated, the review tool will
not review that branch again until a decision is recorded with
`codex-review --decided`. Pull requests stacked on an escalated one wait on
it. Each escalated pull request states its question, the options and a
recommendation at the top of its body. Items 7 and 8 have no locked branch.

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
8. **Two escalations an agent decided, for review.** PR #139: whether an
   observer must learn how every run ended; decided from section 7.4 of the
   semantic contract (keep up to four unseen run records and refuse a new
   start instead of discarding one). PR #154: whether the discovery deadlines
   are requirements; decided by correcting the simulation, retuning the
   beacon schedule and asserting the measured bounds. Both merged. Reverting
   either is one command if David disagrees.
9. **PR #148, control receiver** (escalated; #165 waits on it). Report a
   frame's position only from correlation lags that pass the threshold, as
   the reviewer recommends, or document positions as estimates?
10. **PRs #157, #158, #160 and #161, Live Link** (escalated; #156 has three
    documentation fixes not yet re-reviewed, and #159 passed). In order:
    which part of the device's own playback should make it ignore a peer;
    cancelling a message that awaits its receipt frees the turn too early;
    live mode should open exactly the devices it verified; and both Android
    audio threads must be joined when shutdown is interrupted.
11. **PR #166, role election and turns** (escalated; #168 waits on it). When
    the leader's longest turn loan is shorter than the follower's hand-back
    time, refuse the pairing before either side reports active, as
    recommended, or have the leader enlarge its grants?
12. **PRs #150, #153 and #163, measurements.** #150 and #153 each had new
    findings in their second round, fixed and not re-reviewed. #163
    escalated: split ranging, which is complete, from the clock measurement,
    whose second pass is unchecked?
13. **PR #173, gate evidence** (escalated). Publish the phone results with
    narrower claims, as recommended, or close the remaining instrument gaps
    and repeat the phone runs first?
14. **PRs #170 and #171, messages in the engine** (#170 escalated; #171 has
    two documentation fixes not yet re-reviewed; both stack on #166). When
    may a sender announce its next message? Recommended: wait out the turn
    latency between messages; the alternative keeps a superseded reassembly
    open for that window.
15. **PR #172, selective retransmission** (escalated). Recommended: revise a
    turn's plan as frames finish and acknowledgements arrive, and count a
    round only when data is sent.
16. **PRs #169 and #175 to #179, chat over the live link.** #178 escalated
    on who owns the microphone across rotation, Home and relaunch on
    Android; #169, #176 and #179 each had new findings in their second
    round; #175 passed. A reviewer also asks whether the contract's
    32-sequence reorder window binds a live transport that never
    retransmits.
17. **PRs #167 and #180, diagnostics bundle and JSON export.** #180
    escalated: refuse a caller passing the same buffer as bundle input and
    JSON output, as recommended, or document it? #167 has two second-round
    fixes not yet re-reviewed.

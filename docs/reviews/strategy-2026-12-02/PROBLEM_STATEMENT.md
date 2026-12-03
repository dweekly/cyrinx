# Cyrinx 3.0: where it stands and what to do next (problem statement, 2026-12-02)

Written by the coordinating agent (Claude) at David's request, to put to two outside
reviewers from other model families. Statements marked **measured** come from recorded
runs named in the cited documents. Statements marked **my read** are the author's
judgement and are the part most worth attacking.

## The goal, in David's words

"A system that has high performance in a wide range of acoustic environments."

Cyrinx sends data between devices as sound through ordinary speakers and microphones:
phone to laptop, laptop to phone, in rooms. Version 3.0 is meant to turn a research modem
into a library other programs can use: a C core, Swift and Kotlin bindings, streaming
audio on Apple and Android, a session layer (discovery, roles, turns, messages, reliable
delivery), and a chat app as the first real client. The plan is
[CYRINX_3_PLAN.md](../../CYRINX_3_PLAN.md); the ranked roadmap is [ROADMAP.md](../../../ROADMAP.md).

## Where it stands

### What exists on `main` now (all of it labelled experimental)

Over three days about forty pull requests landed. On `main` there is now:

- a batch OFDM physical layer in C with fifteen registered profiles, a clock-corrected
  coherent receiver, and cross-language replay conformance (C, Swift, Kotlin/JNI);
- a streaming transmitter and a streaming receiver in C;
- a control bearer: Reed-Solomon RS(15,11) over MFSK, encoder and streaming receiver;
- passive and active measurements in C: level, noise, impulse response, delay spread,
  a guard-length policy, two-way ranging;
- a session engine in C: discovery beacons, role election, half-duplex turns, best-effort
  messages, selective-repeat reliable delivery;
- Apple and Android audio adapters, a "live link" that drives the engine over real audio,
  and diagnostics (records, support bundles, JSON export);
- CI on GitHub-hosted Linux runners; macOS gates (tests, sanitizers) run by hand.

Chat over the live link is the last stack still being landed.

### What has been shown over the air (**measured**, see [desk-distance note](../../research/desk-distance-2026-11-30.md) and [launch record](../../LAUNCH_PUSH_2026-11-30.md))

One desk. One MacBook Pro. A Moto G about 20 cm away and a Pixel 7a about 63 cm away
(by acoustic ranging; nobody measured by hand). Nothing moved. Few runs.

- The registered profiles that shipped in 2.0 (5 ms guard) recovered **nothing** at those
  placements: the room's echo outlasts the guard.
- Long-guard "desk" profiles 11 to 13 (43 to 171 ms guards, scrambled, clock-corrected
  receiver) decoded on both phones, one block of 42 lost in one frame.
- Whether a frame arrived also depended on two things the decoder never chose: which Mac
  speaker played (the Moto G failed from the left speaker alone) and whether the Pixel's
  two microphones were combined.
- Discovery, roles and one text each way with receipts: 12 of 12 exchanges.
- Short texts through reliable delivery each way, and one 20 kB transfer each way on the
  Pixel.
- All of that ran on earlier branch heads on 2026-12-01. **Nothing has been re-run over
  the air from `main` since the merges.**
- A session is slow: every control message rides a roughly four-second frame, so a short
  exchange each way costs about 33 seconds of airtime.

### What has only been shown in simulation or on retained recordings

- The control bearer comparison ([write-up](../../spikes/c3-11-bootstrap-bearer-20261130.md)):
  a preregistered comparison of a legacy chirp bearer and the MFSK floor. **Neither met
  the bar.** MFSK was selected by the fallback rule. On five retained Mac-to-phone
  recordings it delivered 32 to 78 of 100 beacons on three and none on two; phone-to-Mac
  it delivered none. Median beacon goodput where it worked: about 10 bit/s.
- The session engine, messages and reliable delivery: a virtual channel only.
- The measurement code: equal to a Python reference on generated and retained inputs.

### The corpus

As far as the author knows, every retained over-the-air recording comes from one
garage and one desk, with two phone models and one laptop (the reviewers can check
`docs/research/` and the manifests under `Tests/Fixtures/`). Parameters were chosen while
looking at those recordings. There is no held-out set.

## What was learned (**my read**, each with the evidence it rests on)

1. **The physical layer's assumptions about rooms were wrong by an order of magnitude.**
   The released profiles leave a 5 ms guard; across 20 cm of desk much of the sound
   arrives after it, and the settings that decoded leave 43 to 171 ms. The fix that worked was brute force: much longer guards, which
   cost throughput in proportion.
2. **The control channel is the weakest part, and it gates everything.** Sessions need a
   robust low-rate bearer in both directions. The selected one fails phone-to-Mac on every
   retained recording and failed its own preregistered bar. Meanwhile long-guard OFDM
   frames crossed the desk both ways. The comparison's rules did not allow a third
   candidate, so "use a short robust OFDM frame for control" is untested.
3. **The transducers matter as much as the room.** Speaker choice, microphone combining,
   a silent primary microphone losing a frame the other microphone carries (issue #143),
   clock offsets of 8 to 30 ppm, and two 20 ms render stalls on the Moto G (#211) were each
   decisive somewhere. None of these is chosen or adapted to automatically today.
4. **Measurement code exists but nothing uses it to choose.** Delay spread, noise floor
   and a guard policy are on `main`. No code path yet sounds a channel and picks a profile
   from the result. Profile choice is manual.
5. **Protocol code landed ahead of evidence.** The session engine went in with ten open
   review findings that each have a reproduction (issue #220), three design choices made
   by agents and not individually reviewed by David, and no over-the-air run on `main`.

## Feedback received, and my synthesis of it

**From David:**
- *"I'm a little concerned we may end up overtraining the system on the exact set of
  recordings / environment we have present."* I think this is right and is the largest
  risk to the stated goal. Guard lengths, the speaker choice, microphone combining and the
  bearer comparison's retained links all come from one place.
- *"I feel like there's a lot in this session that has ended up pretty inefficient."*
  Also right. The review gate required a SHIP verdict and a diff under 2,000 lines; novel
  signal-processing and protocol code ran six and seven rounds without converging, and
  diffs were split and restacked to fit. That gate is now advisory (a review must run;
  any verdict merges) and the size cap is a warning. The cost of the change: `main` now
  carries known defects written down as issues, instead of unmerged branches.
- CI failed intermittently overnight; cause found (Maven Central rate-limiting hosted
  runners) and fixed.

**From the code reviewers (Codex, across roughly a hundred review rounds):**
- Nearly every finding was real and local: numerical edge cases, off-by-ones, timing
  rules that fail under a specific interleaving. Very few faulted an approach.
- The findings never ran out. On the session engine each round found a new interleaving.
  My read: that is what a hand-written protocol state machine without a model or a
  property-based test generator looks like, and more review rounds are the wrong tool.
- Review corrected results, not just code: an echo model decaying twice as fast as
  stated; a comparison harness whose interferer ignored clock offset; a false-delivery
  test that depended on one lucky seed in six.

**My own:**
- Agents (including me) repeatedly overstated what was shown: "works" for one desk,
  "first" for something done before, six hours for a nine-minute run.
- Effort went where review pressure was (edge cases in merged-looking code) and not where
  the goal's risk is (environments nobody has recorded).

## The trade-offs as I see them (**my read**)

- **Breadth of environments against depth of stack.** The stack is now deep (PHY to chat)
  and the evidence is narrow (one desk). Every further layer built on the current PHY
  and control bearer inherits whatever is wrong with them in other rooms.
- **Fixed profiles against adaptation.** Fifteen hand-tuned profiles, chosen by a person,
  against sounding the channel and choosing guard, band, constellation and code rate from
  the measurement. Adaptation is the plan's Rank 5 and 6 and is mostly unbuilt; the
  measurements it needs just landed.
- **Robustness against rate.** Long guards and a 10 bit/s control bearer work where
  tested and are slow. The 2.0 short-guard profiles are fast and fail across a desk.
- **Hardening what exists against learning what is true.** Thirty-odd open issues of
  review findings on new code, against zero recordings from a second room.
- **Simulation against air.** Simulation is cheap, repeatable and what CI can run; it is
  also where the echo model was wrong by a factor of two. Air is slow, needs a person to
  move hardware, and is the only thing that has surprised us.
- **Process rigor against speed.** Blocking review produced a queue; advisory review
  produces debt. Machine-run gates (tests, sanitizers, replay conformance, claim checks)
  stayed blocking throughout and caught real breaks.

## What I would do next, to be attacked (**my read**, not a decision)

1. **Freeze the stack's breadth. Re-run the 2026-12-01 over-the-air demos from `main`**
   so the merged code has at least the evidence its branches had.
2. **Build a held-out corpus before tuning anything else.** Several rooms (small hard
   room, large soft room, car, outdoors, a noisy cafe), several distances (0.2 to 5 m),
   at least four phone models and two laptops, both directions. Record a fixed sounding
   and frame set once. Split by room and device into tuning and held-out, and score
   held-out once per candidate, with the split and metrics written down first.
3. **Make the channel choose the profile.** Sound, measure delay spread and per-band SNR,
   pick guard, band and rate, and verify that choice against held-out rooms. Retire
   hand-picked profiles as the default path.
4. **Reopen the control bearer with a third candidate** (a short, heavily coded,
   long-guard OFDM or single-carrier frame; perhaps spread-spectrum) under a new
   preregistration that scores on the held-out corpus and requires both directions.
5. **Put a model under the session engine** (a small executable specification or
   property-based generator that drives the C reducer through random interleavings)
   before fixing the ten open findings one at a time.
6. **Automate what a person had to notice:** speaker selection, microphone combining and
   silent-channel handling, render-stall detection.

## Questions for the reviewers

1. Is the diagnosis right? What is the most likely reason this system fails in a room it
   has not seen, that this statement misses?
2. Is the order above right? What would you do first, and what would you not do at all?
3. What is the right architecture for robustness across rooms and devices at these
   bandwidths (roughly 1 to 20 kHz through phone and laptop transducers): OFDM with long
   adaptive guards, single-carrier with frequency-domain equalization, chirp or
   direct-sequence spread spectrum, OTFS or another delay-Doppler scheme, or a ladder of
   several? What does the underwater-acoustic and aerial-acoustic literature say that we
   are ignoring?
4. How should the held-out corpus be designed so that it actually detects overfitting,
   with the least human effort? How many rooms and devices are enough to mean something?
   Can measured impulse responses plus a good simulator stand in for part of it, and how
   would we know the simulator is trustworthy?
5. What should the control bearer be, given that it must work in both directions on cheap
   phone speakers, and that the selected one fails phone-to-laptop?
6. How should channel adaptation work (what to sound, what to measure, what to choose,
   how often), and what is the smallest version worth building first?
7. Was landing the session engine with ten open findings the right call, and what is the
   cheapest way to get real confidence in it?
8. What should "launch" of 3.0 mean, and what is the smallest honest claim it could
   make? What evidence would that claim need?

## Where to look

- [docs/research/desk-distance-2026-11-30.md](../../research/desk-distance-2026-11-30.md): the desk result and why the 2.0 profiles failed.
- [docs/spikes/c3-11-bootstrap-bearer-20261130.md](../../spikes/c3-11-bootstrap-bearer-20261130.md): the control bearer comparison.
- [docs/LAUNCH_PUSH_2026-11-30.md](../../LAUNCH_PUSH_2026-11-30.md): what was built and decided in the push.
- [docs/NEGATIVE_FINDINGS.md](../../NEGATIVE_FINDINGS.md): what has been tried and failed.
- [ROADMAP.md](../../../ROADMAP.md): measured 2.0 state, ranks 1 to 10, the research portfolio (ranks 8 to 10).
- [docs/DESK_PROFILES.md](../../DESK_PROFILES.md), [docs/CONTROL_BEARER.md](../../CONTROL_BEARER.md), [docs/MEASUREMENTS.md](../../MEASUREMENTS.md), [docs/SESSION_ENGINE.md](../../SESSION_ENGINE.md), [docs/STREAM_RX.md](../../STREAM_RX.md).
- [docs/research/](../../research/): range ladder, simulation exploration, literature review, two-microphone work.
- Open issues #143, #211, #216, #220, #225 for the defects named above.

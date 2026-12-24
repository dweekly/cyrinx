# Synthesis of the two strategy reviews (2026-12-02)

Written by the coordinating agent (Claude). Nothing here is David's decision; the
recommendation at the end is a proposal. "Checked" means the coordinator opened the file
or ran the search named; everything else is the reviewers' claim.

## In plain English

Both reviewers agree with the statement's main point: the stack is deep and the evidence
is one desk. Both say the statement got the physical-layer story partly wrong, and both
point at the same two results in this repository that the statement left out. They agree
on most of what to do and disagree on how much of the modem to redesign before going to a
second room.

## Errors in the problem statement (both reviewers, checked)

1. **Guards.** Only profiles 2 and 7 (5 ms guard) were sent on 2026-11-30. The released
   profiles have 2, 5 and 16 ms guards; the 16 ms one was never tried at the desk.
   Registered desk profiles 11 and 12 use 85.3 ms and 13 to 15 use 170.7 ms; the 43 ms
   case was an unregistered research setting.
2. **The engine did run over the air, on a branch.** The 12-of-12 figure belongs to a
   stand-in protocol since replaced. On the engine-backed branch the bytes arrived in
   five short-text runs, but a sender reported failure in the first three, because a
   peer that stops while owing the final acknowledgement makes the sender report a
   delivered message as failed.
3. **The control-bearer comparison used synthesized transmissions through nine measured
   impulse responses from one desk**, not retained recordings of the bearer. The live
   link's default control path is an OFDM frame, not MFSK. Real OFDM acknowledgements
   crossed the air in 2.688 s on 2026-11-22 in a research link.
4. **The Moto G's two slow render passes were against an in-memory null sink**, not audio
   hardware. No lost frame was attributed to them.
5. **"Nothing adapts automatically" was too strong.** The desk receiver estimates clock
   offset per frame and chooses primary-only or two-microphone combining from pilots. The
   real hole: acquisition still synchronizes on the designated primary microphone, and
   secondary-only is not among the choices (issue #143).
6. **A model of the session engine already exists** (lifecycle model, randomized walks,
   two-engine fault injection). What is missing is a property that asserts progress: on a
   lossless link an admitted reliable send must complete.
7. **Devices.** An iPhone 17 Pro Max was measured earlier on a near-field path. There is
   no iOS streaming adapter; "Apple adapter" means macOS.
8. **Not everything is labelled experimental**: profile 1 is compatibility and profiles 2
   and 3 are qualified.

## The two results the statement left out (checked in the cited notes)

- **A receive filter trained on a different frame recovered 300 of 300 dense blocks on
  each phone through the unchanged short-guard decoder**
  ([desk-distance note](../../research/desk-distance-2026-11-30.md), line 59). So
  equalizing at the receiver is a serious competitor to lengthening every symbol. It was
  retrospective, stationary and used known training.
- **On the same desk, a changed pose and conditions took a downlink from 867 of 870
  blocks to 169 of 870**
  ([two-microphone note](../../research/live-two-microphone-link-and-ranging-2026-11-10.md), line 321).
  The note says pose, a heater and fan were not separated as causes. Gemini states the
  heater as the cause; the repository does not support that.

## Where the reviewers agree

- **Go to a second room before tuning anything.** A corpus of about six rooms, four phone
  models including a cheap Android and an iPhone, two laptop families, distances from
  0.25 to 2 or 3 m, both directions, with continuous raw recordings. Split into rooms and
  devices used for development and a sealed set opened a fixed, small number of times.
- **Contest the control channel properly**, with real engine message sizes, blind
  acquisition and both directions. Four-second control frames have to go.
- **Do not put a six-second sounding sweep into live sessions.** Adapt from short probes
  or from each frame's own known symbols; start with two data modes per direction.
- **Use whichever microphone heard the packet, and stop assuming a speaker.**
- **Keep the session engine merge; change what blocks release.** Turn the ten open
  findings into executable regressions grouped by cause, and assert progress and
  truthfulness separately. A sender that never hears the last acknowledgement should
  report "unconfirmed", not "failed".
- **Launch with a measured, bounded claim**, not "works in a wide range of rooms". They
  differ on what evidence is enough: see the table below.
- **A simulator must earn trust** by predicting separately recorded packets at the same
  placement, near the failure cliff, before it is used to choose anything.

## Where they disagree

| Question | Codex Astra | Gemini Carbon |
|---|---|---|
| Biggest unknown | Whether two cold devices at ordinary volume find each other and finish a short exchange before the user gives up. Notes speaker warm-up: first-frame error far worse than later frames on the Moto G. | Whether long symbols with a channel estimate frozen for four seconds survive hand motion and moving air at all. |
| The modem | Keep the OFDM codec. Test a channel-shortening filter against long guards. Change waveform only if held-out data shows speaker nonlinearity or fast channel change. | Redesign now: shorter symbols (2048 or 4096 points), per-symbol pilot tracking, independently coded blocks, band edge raised from 300 Hz to 1.8 kHz, timing locked to the first arrival, not the strongest. |
| Control | Compact OFDM first, against the real C MFSK at 240 and 360 ms symbols. | Frequency-hopped MFSK in the style of the JANUS underwater standard for discovery, compact OFDM for acknowledgements; collapse to one modem if OFDM comes within 2%. |
| First step | One auditable cold exchange from `main` on the old desk, then the same build in a second room. | Fix four specific code defects, then record the corpus. |
| What launch needs | An experimental developer preview: named builds, placements and volumes, X of Y cold attempts within T seconds, two rooms, every planned attempt counted. | More: automatic rate adaptation, a pass on unseen rooms and unseen devices, and live 32 to 64 KiB transfers in three rooms on four devices. |
| Primary score | Cold-start, two-way, byte-verified delivery by a deadline. | Delivery and goodput thresholds on a sealed set (its numbers are its judgement). |

## What was checked, and what was not

- Checked in code: the timing lock takes the matched-filter peak minus 24 samples
  (`cyrinx_bulk.c`, near line 2059; Gemini's line numbers had drifted); the post-chirp
  guard is fixed at 2048 samples; `cyrinx_session.c` calls `abort()` at lines 119 and
  133; the live link's self-echo margin defaults to 9600 samples (200 ms).
- **Not checked, and cheap to test digitally:** Gemini's claim that a reflection stronger
  than the direct path makes the decoder lock late and fail even inside a 171 ms guard;
  that 200 ms is shorter than the phones' own output latency, so a device hears its
  own transmission after the gate reopens. The 321 and 342 ms figures in the gate
  evidence note are output buffer capacities when full, not measured playout delay; a
  digital test may use them only as hypothetical delays, and the defect is not
  reproduced on a phone until a playback timestamp or loopback measurement shows it; that the
  Mac plays identical audio from both speakers.
- Gemini's diagnosis of the MFSK uplink failure rests on a wrong symbol length: it
  describes 2.5 ms symbols smeared by a 40 ms tail, where `docs/CONTROL_BEARER.md` gives
  the tested geometry 120 ms symbols with a 45 ms detector skip. Its reason for
  replacing the bearer is therefore not established; the control comparison must not
  take it as given.
- Gemini misquoted the statement in places (a "25 cm" placement, phone model names, the
  order of the proposed steps). Its physics numbers for motion and thermal drift are
  calculations, not measurements here. Codex makes the same motion point and says plainly
  that the repository has not isolated it as a cause.
- Citations looked up by the coordinator (search results, not full texts):
  the Watermark benchmark (van Walree et al., IEEE Journal of Oceanic Engineering 2017,
  doi 10.1109/JOE.2017.2699078); Getreuer et al., "Ultrasonic Communication Using
  Consumer Hardware", IEEE Transactions on Multimedia 2018 (doi 10.1109/TMM.2017.2766049);
  Prawda, Schlecht and Välimäki, JASA 2024 (doi 10.1121/10.0028172); Melsa, Younce and
  Rohrs, IEEE Transactions on Communications 1996; JANUS as frequency-hopped binary FSK
  over 13 tone pairs (the specific 2014 conference paper Gemini cites was not found by
  that search). Every other citation in the two reviews is an unverified lead.

## Known errors in the Gemini review (found by a Codex review of this record)

The reply is kept as received with a banner at its top; follow [PLAN.md](PLAN.md), not it.

- **Rank 5, MFSK diagnosis.** The tested geometry `S120_K45` has 120 ms symbols with the
  first 45 ms skipped, in eight simultaneous blocks of 16 tone choices each, not 2.5 ms
  symbols and not 8-ary. A 40 ms tail cannot smear 16 earlier symbols into the detector.
  The diagnosis is withdrawn; whether hopping helps is an open question.
- **Rank 8, Android delay.** 321 and 342 ms are output buffer capacities. Neither the
  late self-echo nor the claimed cushion against underrun follows from capacity.
- **Section 3, "exact same WAVs".** A recording of an OFDM packet contains no
  single-carrier transmission. Different waveforms are compared by synthesizing each
  through the same measured channel and noise, then by paired air trials.
- **Ranks 3 and 4, test instructions.** `cyrinx_bulk_decode` and `cyrinx_bulk_decode_2ch`
  do not exist. For a registered desk profile the entry point is `cyrinx_batch_decode_v2`
  in `cyrinx_batch.h`; the dead-microphone test passes two channel views with the first
  zeroed and the second unchanged.
- **Rank 5, chirp-removed test.** With the chirp removed the control receiver cannot
  locate the frame, so the test must demodulate from a known start for both the original
  and the chirp-zeroed waveform, everything else identical.
- **Rank 6, whole-frame retry.** The receiver checks blocks individually and the session
  resends only unconfirmed segments (`docs/SESSION_MESSAGES.md`); a transient can damage
  several blocks but does not force the whole frame to be resent.

## Revised recommendation (the coordinator's proposal)

Codex's order, with Gemini's cheap tests pulled forward, because they need no hardware
and either confirm or kill specific redesign claims before any redesign is funded.

1. **Change the scoreboard**: cold-start, two-way, byte-verified delivery by a deadline,
   at a volume someone would use, with every failed attempt and its failure stage counted.
2. **One auditable cold exchange from `main` on the existing desk**, each direction, each
   phone, with both endpoints' timelines. The phones are connected; agents can do this.
3. **Three digital tests of Gemini's claimed defects** (late lock on a stronger
   reflection; a dead primary microphone; the self-echo gate against measured latency).
   Fix what reproduces.
4. **The same build in a second room**, unchanged, cold attempts first, then sweeps and
   packet recordings. This needs David or someone to carry the hardware. Then the larger
   corpus and the sealed split.
5. **Session engine**: the ten findings as regressions, a progress property on a lossless
   link, "unconfirmed" as a result, no `abort()` in the library.
6. **Control contest** on development rooms: compact OFDM, C MFSK at 240 and 360 ms, and
   hopped MFSK.
7. **Bulk**: receive-side channel shortening against long guards; shorter tracked symbols
   only if the second-room and motion recordings show the channel aging within a frame.

Not now: live sounding sweeps, per-bin loading, OTFS, more chat features, any promise of
a stable interface.

## Decisions (David, 2026-12-02)

Asked as four questions with the options named; these are his answers.

- **What 3.0 optimises first: a cold short message.** Two idle devices find each other
  and exchange a short message both ways, with receipts, by a deadline, at normal volume.
  Sustained file rate is second.
- **The launch bar: a developer preview.** Named builds, placements and volumes; X of Y
  cold attempts within T seconds; two rooms; every planned attempt counted. Not the
  wider bar of unseen rooms and devices with rate adaptation.
- **iPhone is in scope for 3.0.** An iOS streaming adapter is to be built and iPhone
  belongs in the launch claim.
- **Still open:** who makes the second-room recordings and when. David is away for days
  to weeks and cannot move hardware.

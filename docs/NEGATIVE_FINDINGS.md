# Negative Findings — Things That Did Not Work (and Why)

## In plain English

This is the project's list of failures: ideas that did not help, beliefs that turned out wrong, and
faults that took a long time to find. It is kept so that nobody repeats them. The numbered entries are
for people working on the code; these are the lessons that matter most to anyone else:

- **On the desk tested, echoes were the problem, not weak sound.** Echoes ran into the next piece of
  the signal. Longer gaps between pieces and a better receiver made it work there, at the cost of
  speed (entries 1 and 13).
- **Several "impossible" results were faults in our own code.** One method seemed broken until the bug
  was found in the test program (entry 12), and desk distances were written off before the
  receiver was improved (entry 13).
- **Neither phone tested could answer in silent, ultrasonic sound** with this modem's kind of signal.
  Their speakers did not hold a steady enough tone above about 18 kHz. A different kind of signal might
  still work (entries 9 and 10).
- **With the phone resting beside the keyboard, one laptop speaker beat two playing the same thing,** and a
  soft cloth under the phone beat bare metal (entries 7 and 8).
- **A frame full of zeros was lost** on all five of the older profiles, because of how the transmitter limits
  loud peaks. The newer profiles scramble the bytes first (entry 26).
- **Pushing further for speed did not pay off** in the touching-distance tests: still shorter gaps were
  erratic, and less error correction lost too many blocks (entries 21 and 22).

Some entries were corrected by adding a dated note and others by rewriting them, so read an entry to its
end: a later sentence can overrule an earlier one. Terms are in the [glossary](GLOSSARY.md).

## About this record

Started 2026-06-10; later entries carry their own dates. A durable record of dead ends, disproved hypotheses,
and hard-won "don't do that" results from the acoustic-link work, so they are
never rediscovered the expensive way. Each entry: what was tried, what was
measured, and the takeaway. Positive results live in
[ACOUSTIC_BULK_PHY.md](ACOUSTIC_BULK_PHY.md), [ULTRASONIC_BAND.md](ULTRASONIC_BAND.md),
[IOS_HIL.md](IOS_HIL.md); the lab notebook is [../scratch/hw20k/NOTES.md](../scratch/hw20k/NOTES.md).

Convention: "measured" = observed on real hardware or in a controlled digital
loopback; numbers are quoted as measured.

## Physical layer / waveform

1. **Cyclic prefix sized only to "cover the delay spread" is the wrong mental
   model.** CP 768 @48k = 16 ms works on the palm-rest channel whose −30 dB
   delay spread is ~21.7 ms. The link survives because most energy arrives
   early (within the CP) and the receiver tolerates the low-level tail — NOT
   because the CP engulfs the whole tail. Conversely, when the *strong* energy
   exceeds the CP (desk, below), no CP within reason saves it. Size CP to the
   strong-tap spread, not the −30 dB point.

2. **Channel-estimate smoothing across subcarriers destroys the estimate under
   multipath.** With bulk/multipath delay, H's phase rotates multiple cycles
   across a few bins; a moving-average across bins averages out the phase →
   garbage. Only the (real, positive) noise variance may be smoothed. H itself
   must stay per-bin.

3. **Hard-clipping for PAPR control is harmful; but PAPR was NOT the BPSK
   culprit.** Replacing the brick-wall `np.clip` with a tanh soft-limiter
   slightly *regressed* the working cases (selftest EVM 0.022→0.080) without
   fixing BPSK. Measured per-symbol PAPR is ~equal across constellations
   (BPSK 11.2 dB, QPSK 11.3, 16-QAM 11.6, 64-QAM 10.9), so PAPR does not
   explain the BPSK failure. See entry 12.

4. **The original conclusion “uniform 64-QAM does not close” was too broad;
   high-rate 64-QAM is what failed.** In the June profile, 64-QAM r3/4 decoded
   0/339 blocks at EVM 0.173. Cyrinx 2.0 later closed uniform 64-QAM by using
   CP96, fewer pilots, rate 2/3, and pilot-local LLR weighting. That does not
   exonerate aggressive coding: the prospective accepted-class result recovered
   4,215/4,280 blocks (98.4813%), below its 99.9667% baseline, while r3/4 and
   r5/6 screens were substantially worse. The takeaway is to quote the complete
   modulation/coding/pilot/CP profile, not a constellation-only “ceiling.”

5. **Stream-end fade kills the final OFDM symbol.** The macOS output chain
   tapers the last ~10 ms when a stream stops; with a frame-wide interleaver,
   one dead symbol contaminates every FEC block (raw BER 0.000 on symbols
   0–14, 0.264 on the final symbol). Fix: append ≥0.3 s trailing silence to
   the transmit waveform (part of the TX contract).

6. **Overconfident LLRs from one corrupted symbol poison Viterbi.** A single
   bad symbol in 16 (≈1.7% raw BER, trivially correctable in principle)
   dropped decoding to 0–1 of 6 blocks, because its wrong LLRs carried full
   confidence through the interleaver. The 2026-06 fix used one global pilot
   EVM² value per symbol. Cyrinx 2.0 retains that burst-erasure signal and adds
   known-pilot-only local-frequency residual weighting. On the same fresh
   captures, local weighting recovered 4,215 blocks versus 3,868 for the frozen
   global-only decoder (+347; all eight candidate runs improved, none
   regressed). Payload, decoded bits, and CRC outcomes must remain outside this
   reliability estimate.

## Spatial / transducer geometry

7. **Driving both Mac speakers with the same signal wrecks the link.** With
   the phone at the left palm rest, the right speaker arrives ~3× weaker with
   decorrelated phase; the L+R sum gives composite EVM ~0.5 (fails) vs ~0.06
   left-only. Transmit from the near speaker only (or do real per-subcarrier
   2×2 MIMO — blind summing is not MIMO).

8. **Direct chassis contact is WORSE than the soft cloth, not better.** No
   cloth (metal-to-metal palm-rest contact): median SNR 10.5 dB → QPSK,
   14.7 kbps. On ~½″ cloth: ~22 dB → 16-QAM, 36.5 kbps. Structure-borne
   coupling raises the noise floor / adds buzz; the cloth is acoustically
   beneficial, not incidental. (Quantifies the legacy walkthrough's warning.)

9. **Phone speakers cannot carry a coherent ultrasonic uplink (>18 kHz).**
   Both Pixel 7a AND iPhone 17 Pro Max speakers are phase-incoherent above
   ~18 kHz: single-tone STFT phase-jitter std 0.006–0.055 rad at 8 kHz vs
   ~11–19 rad (iPhone) / ~10–31 rad (Pixel) at 19.5–22 kHz, across 8 reps.
   They radiate ultrasonic *power* (a stationary multitone PSD reads 27.8 dB
   "SNR") but the phase is scrambled, so coherent OFDM/QAM yields EVM ~1.0
   (SINR ~0 dB). Power-per-bin ≠ phase coherence. An inaudible uplink on these
   routes needs non-coherent (MFSK/OOK) modulation. The failure reproduced on
   both tested phone models; two models do not establish a universal
   consumer-micro-speaker limit.

10. **96 kHz sampling does not rescue the ultrasonic uplink — it's the
    transducer.** a2m (phone→Mac) in 18.5–21 kHz fails at 48 kHz too, so the
    96 kHz path is not the problem; entry 9 is.

## Modulation / coding choices

11. **Naive per-bin adaptive bit-loading UNDERPERFORMS uniform.** Several
    variants measured worse than uniform QPSK (14.74 kbps) on the 10.5 dB
    contact channel: per-bin at rate 3/4 → 0 blocks; flat-margin loading → 0;
    QPSK threshold set at 12 dB (too high) → 7.07 kbps (discards bins that
    uniform QPSK+FEC handles fine). Only a *calibrated* scheme won (16.15 kbps,
    +10%): QPSK floor at the FEC's actual reach (~5 dB), upgrades to 16/64-QAM
    on clearly-strong bins, **rate kept at 1/2**. Lesson: bit-loading thresholds
    must track measured FEC coding gain, not a flat SNR margin; pairing
    aggressive loading with a weaker code rate is a double hit.

12. **The "1-bit (BPSK) bins are broken" failure was a bug in the Python
    reference modem, not a property of the waveform or the receiver (issue #4,
    fixed).** `qam_map` in `scratch/hw20k/modem.py` computed `1 - 2 * bits` on
    a `uint8` array. Under NumPy 2 that arithmetic stays `uint8` and wraps, so
    a 1 bit was transmitted as +255 instead of −1. Every BPSK data bin was
    therefore up to 255× too large, the frame's peak normalization shrank the
    sync symbols to match, and the receiver saw the recorded 77× mismatch
    between sync-derived |H| and data-symbol pilots. Before the fix, digital
    loopback gave uniform BPSK 0/2 blocks (EVM 78.7) and a {1,2} mix 0/3; after
    it, 2/2 and 3/3 with EVM about 0.011, and the C codec and the Python
    reference decode each other's BPSK frames
    (`scratch/garage/test_bpsk_parity.py`). The C codec maps BPSK in floating
    point and never had the bug. What this entry used to conclude was wrong on
    two counts: it was a transmit scaling problem, and it was not a
    receiver-side windowing issue. The PAPR, clip-shape and normalization
    experiments in entry 3 were measured against the broken mapping. Lesson: a
    failure that survives noiseless loopback is a code defect until the
    constellation itself has been printed and checked. BPSK is now usable in
    loopback; it has **not** been measured over the air, so a QPSK floor in a
    plan is a choice awaiting that measurement, no longer a workaround.

13. **Coherent CP-OFDM cannot link in a reverberant desk geometry, at ANY
    MCS.** Phone off-chassis on a desk ~7″ from an elevated (5″ stand) laptop:
    16-QAM r3/4 → 0/375; QPSK r1/2 → 0 (EVM ~2); BPSK r1/2 + 32 ms CP → 0/125
    (this cell is not evidence: if it was sent by the Python reference it
    carried the entry 12 mapping bug, and which implementation sent it was not
    recorded);
    NFFT 4096 / CP 2048 (43 ms) → 0 (EVM ~1.0). Not signal loss — chirp sync
    locks cleanly (matched-filter peak/mean 104) and broadband power is
    present. Cause: Schroeder delay spread 35.8 ms at −10 dB (82 ms at −20 dB),
    far beyond any practical CP; deep frequency-selective nulls. The only thing
    that linked here was non-coherent MT-FSK (89–267 bps). Lesson: when the
    *strong* delay spread exceeds the CP cap, stop climbing the OFDM ladder and
    switch waveform class (non-coherent MFSK / spread-spectrum), or reposition.

    **Amended 2026-11-10: "at ANY MCS" no longer stands, and the lesson is too
    strong.** At 2.5 ft on a desk (Mac ↔ Pixel 7a, −10 dB spreads of 45–50 ms
    and 99–110 ms) the same failure reproduced: 0 blocks at 16 ms and 43 ms
    guards, full band, EVM near 1.0. But with a guard of 85–171 ms **and** the
    capture resampled to remove a 28 ppm clock offset between the devices,
    coherent OFDM carried verified payload in both directions, repeated five
    times (up to about 17 kbps Mac → Pixel, about 6 kbps Pixel → Mac). The failed
    captures held 9–16 dB of usable signal-to-interference once the guard
    reached 43–171 ms; the decoder does not account for the clock offset on
    long symbols, and that, not a lack of signal, is what failed. The clock correction was applied offline to real
    captures, at one stationary position. Record and limits:
    [docs/research/range-ladder-2026-11-10.md](research/range-ladder-2026-11-10.md).
    What still holds: guards of 43 ms and below decode nothing full-band here.

    **Amended again 2026-11-10 (evening): the decoder, more than the clock, was
    what failed.** Replaying the same captures showed the per-symbol pilot
    timing fit reporting slides of up to a sample that were not there, which
    loses whole frames on wide, long symbols; it reproduces in simulation with
    white noise alone. With a research fit that uses all pilots coherently,
    and a clock offset estimated from each frame's own training symbols,
    ten of eleven five-times-repeated cells decode all or all but one of
    their blocks with nothing hinted and the eleventh decodes 314 of 350 (17.5 kbps Mac → Pixel, 12.6 kbps Pixel → Mac), and
    full-band QPSK decodes with no clock correction at all. Offline replay of
    one desk session; the research fit is not in the shipped decoder. Full-band
    43 ms guards now decode a minority of blocks; 16 ms still decodes nothing.
    Record:
    [docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md](research/pilot-fit-and-blind-clock-correction-2026-11-10.md).
    Run live later the same evening, the same receiver repeated those figures
    on new transmissions, and combining the phone's two microphones carried
    39.0 kbps Mac → Pixel (867 of 870 blocks, five runs) and 16-QAM in full at
    a 43 ms guard on a single run:
    [docs/research/live-two-microphone-link-and-ranging-2026-11-10.md](research/live-two-microphone-link-and-ranging-2026-11-10.md).

14. **`minimodem` above 300 baud failed on one pair of devices, and not on every
    pair.** From a Mac to an iPhone, touching, 300 baud decoded (237 bps), but
    600, 1200 and 2400 baud returned 1–2 garbage bytes. From the same kind of
    test with a Pixel 7a a month later, 1200 baud got 99.8% of the text right
    (about 958 bps), while 600 and 2400 still failed (at most 3%). The 600 baud
    failure is unexplained. minimodem has no error correction and does not
    correct for echoes; it is made for a different channel. Record: "minimodem
    honor-defense run" in [the lab notes](../scratch/hw20k/NOTES.md).

15. **An adaptive sounder that punts to "reposition" is the wrong behavior.**
    First version refused to transmit when the channel looked hard. Corrected:
    always attempt the most robust feasible tier (down to a non-coherent floor);
    "reposition" is advisory text only.

## Platform / tooling gotchas

16. **Android silently records all-zero PCM when the activity is not
    top-visible.** A secure-lockscreen bouncer or an expanded notification shade
    triggers the audio policy's capture silencing (`dumpsys audio` shows
    `rec ... silenced`). Fix: `setShowWhenLocked(true)` + `setTurnScreenOn(true)`,
    `cmd statusbar collapse`, and a wake sequence before every capture. Battery
    saver at low charge re-dozes the screen despite `svc power stayon`.

17. **iOS records mono by default and devicectl denies launch on a locked
    device.** The HIL app's capture collapses to channel 0 (so two-mic MRC is
    unavailable on iOS until stereo capture is added — iOS 14+ supports it via
    the input data source `.stereo` polar pattern). `xcrun devicectl` requires
    the iPhone awake/unlocked, and iOS silences the mic when the app is not
    foreground (the iOS analog of entry 16).

18. **Signing: the project.yml default team `W4XG9926YS` is not a valid Xcode
    account on this Mac.** The working team is Primatech Paper Co LLC
    `V83C69HYSQ` (matches the installed Apple Development cert). With that +
    automatic signing + `-allowProvisioningUpdates`, device install/launch is
    non-interactive.

19. **Diagnostic tooling that doesn't share the system-under-test's exact
    config fabricates results.** An early debug script mixed module-level
    FFT/CP constants with a differently-configured modem and produced a
    fictitious "0 dB sync consistency" reading that misdirected the
    investigation for a round. Diagnostics must take the same `Config` object.

20. **“Both microphones are captured but only mic0 is decoded” is now a
    historical limitation, not current Pixel behavior.** Android captures the
    two direct Pixel microphones with 48 kHz stereo `UNPROCESSED`, and the C
    receiver can select mic0 or MRC using held-out known pilots. Selection on
    payload, decoded data, ordinary data-bin EVM, or CRC would leak outcome
    information and invalidate the benchmark. iOS stereo capture and broader
    device-policy validation remain incomplete.

21. **CP48 is below the retained reliability-qualified CP floor for this Pixel
    route, even though it can occasionally look fast.** Two opposite-order
    one-pair screens produced 93/107 blocks
    (63.277 kbps) and 64/107 (43.546 kbps), while both paired CP240 baselines
    recovered 75/75. That order sensitivity is precisely why the faster single
    observation was not promoted. CP96 is the retained Cyrinx 2.0 choice.

22. **Weakening FEC above rate 2/3 did not buy usable goodput in the tested
    Pixel screens.** A 64-QAM r3/4 screen recovered 87/121 blocks (57.925 kbps)
    against a 75/75
    baseline. The 64-QAM r5/6 screens recovered only 24/134 at volume 50 and
    21/134 at volume 60 (15.979 and 13.982 kbps). More drive did not rescue the
    weaker code. A rate near 0.70, between 2/3 and 3/4, is a future hypothesis,
    not a measured result.

23. **Extending the lower band edge to 600 Hz failed its predeclared screen and
    provided no evidence of added capacity.** The candidate recovered 60/110
    blocks and delivered 39.948 kbps, versus 77/77 for its paired conservative
    baseline. There was no simultaneous same-MCS 1.1 kHz control or reverse-
    order run because the branch stopped at its declared gate, so this does not
    isolate the lower edge causally. It is sufficient evidence not to promote
    the 600 Hz branch.

24. **The tested longer-frame and sparser-pilot campaigns did not produce a
    monotonic amortization win.** In separate zero-gap campaigns, pilot spacing
    16 at 64 symbols measured 69.110 kbps and 97.009% block success; spacing 32
    measured 68.960 kbps and 93.311%; spacing 64 with 96 symbols measured
    69.652 kbps and 90.666%. A 128-symbol, spacing-16 campaign measured
    66.102 kbps and 89.093%.
    Across separate sessions/configurations, that observed mean was only
    ~0.34% above the fresh 64-symbol, 250 ms-gap result; it is not a causal
    estimate of either length or gap. The candidate's paired advantage decayed
    from ~24.6 kbps in the first pair to 6.1–8.7 kbps in the final two. The
    baseline remained near 48.9 kbps. The failure is consistent with
    time-varying channel error that high-order QAM exposes, not fixed
    transaction overhead. A randomized length/gap factorial remains required.

25. **A naïve fixed-comb pilot tracker is not a complete channel-drift fix.**
    Re-observing the same pilot frequencies each symbol leaves the channel
    between them interpolated, so frequency-local changes can remain invisible.
    Making hard 64-QAM decisions part of the update can also propagate an early
    error. Decision-directed tracking at `alpha = 0.05` is therefore research
    only; it has not earned a prospective headline. The controlled next test is
    a denser or frequency-staggered known-pilot lattice, optionally paired with
    a code rate near 0.70.

26. **Sparse, zero-padded payloads did not decode, even with no channel.**
    The bulk codec maps payload bits to the waveform with no scrambler. In digital
    loopback through the C codec on 2026-11-22, an all-zero frame, a frame of
    128 data bytes followed by zeros, and a frame with eight data bytes at the
    start of each otherwise-zero block each recovered 0 of 560 blocks across
    the five registered profiles. The blocks carrying data were lost with the
    padding. Dense pseudorandom data and a repeated 0x71 byte recovered
    560/560. `cyrinx_batch_encode` documents zero-padding of a short payload
    as its contract, so that documented path lost a 128-byte payload. The
    effect is not all-or-nothing: on profile 1, 6,400 bytes of 0x71 followed
    by zeros recovered 11 of 75 blocks and 19,199 bytes recovered all 75. The
    amount of zero fill a frame tolerates is uncharacterized.
    The cause is the transmitter's amplitude clip. A zero payload puts about
    95% of the data bins on one constellation point, which raises the
    peak-to-RMS ratio of the multicarrier section from about 4.6 for random
    data to 26 to 28, and the 3.3-sigma clip then flattens the peaks that
    carry the frame. With the clip switched off, in a build that differs only
    in the limit on `clip_sigma`, every tested pattern recovered every block on
    all five profiles, through the unchanged receiver. For the all-zero payload
    recovery returned between 15 and 20 sigma on profiles 1 and 2 and between
    20 and 30 sigma on profiles 3 to 5. Any constant fill that codes to one
    constellation point behaves the same way: an all-0xff frame recovered every
    block on profiles 1 and 2 and none on profiles 3 to 5. Reproduce with
    `scratch/garage/zero_payload_mechanism.py`.
    XOR with a fixed pseudorandom mask before encoding restored 560/560 in
    the same loopback. Over the air, in one six-frame broadcast, the same mask
    took a Moto G (2026) from 0/2 to 2/2 records recovered
    ([record](research/receiver-tracking-and-acoustic-acks-2026-11-22.md)).
    Reproduce the loopback with
    `scratch/garage/payload_whitening.py`; the Swift package test
    `zeroHeavyFrameRecoversNoBlocks` pins the unscrambled behavior. The Swift
    `BatchPHY.encode` rejects a short payload for this reason. A scrambler in
    the codec changes the waveform, so it was added as new profiles: IDs 6 to
    10 are profiles 1 to 5 with the payload and CRC bits scrambled, reached
    through the C v2 profile type and batch entry points. In digital loopback
    they recover every block of the zero, 128-byte and sparse patterns
    (`CyrinxScrambledBatchTests`). They are experimental. An over-the-air
    screen of two of them gave no answer, because nothing decoded at the
    bench's placement, control frames included (entry 28;
    [SCRAMBLER_PLAN](SCRAMBLER_PLAN.md)). Profiles 1 to 5 still fail as
    described here.

27. **The batch input layout was not the same on 32-bit x86. Fixed.** The
    versioned structures pin their sizes with compile-time assertions, which
    had only been evaluated on 64-bit hosts. Compiling the C core with the
    Android NDK on 2026-11-22, they held on arm64-v8a, armeabi-v7a and
    x86_64. On 32-bit x86 the batch channel view was 28 bytes, not 32,
    because that ABI aligns a 64-bit integer to four bytes and the view is a
    pointer followed by 64-bit counts; the batch input, which holds two
    views, was 72 bytes, not 80. The build refused that ABI at the
    assertion, so nothing ran there with a different layout. David asked for
    32-bit x86 to be supported (2026-11-22). The view's first 64-bit member
    now carries eight-byte alignment on every ABI (`CYRINX_ALIGN8`), which
    changes nothing where the alignment was already eight, and every field
    offset of the view is asserted. All four ABIs now build
    (`.venv/bin/python scripts/check-abi-layout.py`). The decoder was also
    built and run as a 32-bit x86 Linux program, with the Android x86 ABI's
    floating-point settings, on the five checkout replay fixtures: identity,
    receiver decision, mask and every payload byte matched the macOS arm64
    build (`.venv/bin/python scripts/check-x86-32.py --host <linux host>`).
    Not tested: the Android runtime or JNI on 32-bit x86, for which no
    device or emulator was available. This covers the Cyrinx 3 versioned
    structures only: the ABI header, the profile, and the batch channel
    view, input and result. The 2.x structures make no such promise and
    still differ on 32-bit x86, where a double also aligns to four bytes:
    `cyrinx_bulk_diversity_diagnostics` is 60 bytes there and 64 on the
    other three. Each is filled and read within one build, so the
    difference changes no result, as the 32-bit run above shows for the
    two-channel fixtures that use that structure. The lesson is general:
    a 64-bit integer or double that follows a pointer or a 32-bit member
    needs explicit alignment in any future versioned structure.

28. **The over-the-air screen of a scrambled profile gave no answer: no
    frame decoded at the bench's placement, the unscrambled control frames
    included.** On 2026-11-22 the Mac's speakers, at 88% output, played
    frames to a Pixel 7a and a Moto G (2026) as they lay on the bench. Their
    distance and position were not measured; the same day's earlier
    recordings from this bench are labelled as behind the monitor. Each run
    sent two 128-byte records, each on a scrambled candidate profile and on
    its unscrambled parent, between dense control frames. Three runs are
    valid:

    - candidate 7, parent 2, with dense controls on the candidate only;
    - candidate 6, parent 1, with dense controls on the candidate only;
    - candidate 6, parent 1, with dense controls on both.

    In all three, on both phones, the batch receiver completed every decode
    and found no CRC-valid block in any frame. In the third run that
    includes the dense frames of profile 1, the unscrambled geometry
    released in 1.x. A placement that loses the parent profile's own dense
    frame cannot show what the scrambler adds, so the runs say nothing about
    recovery, for or against.

    **These measurements did not isolate the cause.** They show three
    things. A control frame's power was 23 to 25 dB above the noise for
    profile 7 and 29 to 33 dB for profile 6; that compares one channel's
    power during a frame with the noise after the transmission, and is not
    the signal-to-noise ratio on a data carrier or a measure of interference
    during a frame. The strongest arrival after the first chirp's peak came
    355 to 408 samples later, 0.7 to 4.2 dB below it; profile 7's cyclic
    prefix is 240 samples and profile 6's is 768. And the research receiver,
    with either pilot fit and its clock-offset search, recovered 0 of 75
    blocks of every frame, scored by byte agreement after removing the
    scrambler mask where one applied. Profiles 2 and 3 were qualified
    near-field, and nothing here contradicts that. The same day's earlier
    broadcast that did recover records at this bench used a QPSK rate-1/2
    research geometry with an 8,192-sample cyclic prefix, which is not a
    registered profile (entry 26).

    The recordings do show one effect of the scrambler, in level and not in
    recovery. An unscrambled 128-byte record padded with zeros was
    transmitted 4.9 to 5.2 dB below a dense frame, because its tall peaks
    set the scale, and was received 3.7 to 4.9 dB below. The same record on
    the scrambled profile was transmitted at the dense frame's level and
    received within 0.7 dB of it.

    A fourth run is retained and unused: the script reused a recording
    name, the harness matched an earlier run's log lines, and both captures
    were cut. The script now names each recording uniquely and checks its
    length.

    Reproduce the scores and the three measurements from the local archives
    `scrambler-air-20261122-a`, `-c` and `-d` with `.venv/bin/python
    scratch/garage/scrambler_air_screen.py replay DIRECTORY` and
    `scratch/garage/scrambler_air_diagnose.py DIRECTORY`. The screen needs a
    placement where the parent profile's dense frame decodes through the
    batch receiver, or a receiver that decodes at this one. It was not rerun
    there because the phones would have to be moved by hand.

    **Rerun on 2026-11-30, candidate 7: no answer again.** The phones were
    reported plugged in and ready; where they lay was again not measured.
    The Mac's output was at 94%, and the checkout was `main@9a97744`. On
    both phones every decode completed and no block of any of the eight
    frames was CRC-valid, the dense controls of profile 2 included. The
    Moto G's recording differs from 2026-11-22: a control frame's power was
    32.6 dB above the noise, against 24.5 dB, and the strongest later
    arrival was 23.1 dB below the first chirp's peak, 119 samples after it,
    against 1.3 dB below. The research receiver's error vector magnitude on
    the Moto G was 0.78 to 1.21, against 1.23 to 3.19, and it still
    recovered 0 of 75 blocks of every frame. The Pixel 7a read 21.9 dB
    above the noise, with a later arrival 8.3 dB down at 733 samples.
    Profile 2 is the Moto G's near-field profile, so a stronger and cleaner
    arrival on that phone that still decodes nothing is not explained by
    these measurements. Whether the placement is still too far, or
    something else in the path is at fault, is untested. Archive:
    `scrambler-air-20261130-a`; the same two commands reproduce it.

29. **In simulation through the 2026-11-30 placements' measured responses, the C control
    bearer at 240 and 360 ms symbols, a frequency-hopped variant of it, and the four-second
    frame bearer each failed the preregistered control-transaction bar; a compact OFDM frame
    passed.** In a preregistered comparison on 2026-12-02
    ([write-up](spikes/c2-compact-control-frame-20261202.md)), beacon-and-reply and
    grant-and-receipt exchanges were built from observed sequences of simulated trials (each
    transmission plus the live link's 0.65 s overhead), with completion within 10 s in at least
    143 of 150 sequences required in every cell. The C bearer lost 16 to 43% of messages phone
    to Mac on the Moto G link (16 and 64 bytes, both geometries); at 240 ms it finished 91 to
    139 of 150 exchanges in 10 s, and at 360 ms 127 to 141 beacon exchanges and no
    grant-and-receipt, whose one round alone takes 13.5 s. The hopped variant, four
    disjoint tone banks with 60 ms symbols, delivered more on the Moto's uplink (291 of 300
    beacons against 239 for the 240 ms C bearer) and far less on the Pixel's uplink (102 of 300
    beacons, 8 of 300 64-byte messages, against 285 and 273); the designs differ in more than
    hopping, so the cause of either difference is not isolated. The frame bearer delivered nothing to the Pixel on microphone 0 alone (the
    retained recording at that placement agrees; with both microphones the recorded frames
    decoded), and one round takes 9.5 s. Simulated only: linear responses with additive room
    tone, no device nonlinearity or motion. Reproduce with
    `.venv/bin/python scratch/spikes/control_frame_c2/spike.py run --split score` (README there).

30. **In simulation, one strong echo whose length changes slowly breaks desk profiles 11 to 14.**
    On 2026-12-24 a still direct sound plus one echo lengthening at 3 mm/s lost data
    on profiles 12 and 13 with the echo at 0.4 of the direct sound's strength, and on profiles
    11 and 14 at 0.6. The same echoes standing still lost nothing, and the result was nearly the
    same from 3 to 300 mm/s. The receiver estimates the channel once and holds it through
    a frame of about four seconds: the same echo step costs nothing before the training symbols
    and breaks the frame after them. Profile 15 was not tested. Simulated only: two paths, white
    noise, no hardware response; no moving phone has been recorded to check it. See
    [the write-up](research/moving-echoes-2026-12-24.md); small cases are tests in
    `scratch/sim/cases.json`.

## Measurement-integrity reminders (process, not physics)

- **Set-membership block verification overstates correctness.** Counting any
  CRC-valid block that appears in the expected set does not prove ordered
  stream reconstruction. Use ordered verification (block *j* == payload position
  *j* of the attributed frame).
- **A stationary multitone PSD overstates capacity for phase modulation.** See
  entry 9: PSD measured 27.8 dB while coherent OFDM got SINR ~0 dB.
- **Trailing silence is excluded from the goodput "span".** Honest for long
  streams (amortizes) but inflates short 5-frame runs vs a gross accounting;
  report both.
- **Inter-frame gaps define a measurement class.** The accepted 36.571 kbps and
  Cyrinx 2.0 65.875 kbps results both use four 12,000-sample gaps. A zero-gap
  result is useful but must be labeled separately; it is a scheduling change,
  not an algorithmic throughput gain.
- **A "22 kbps capacity calculation" is not a measurement.** The predecessor
  stack claimed ~22 kbps from an arithmetic formula while actually measuring
  ~0.27 kbps OTA. Always quote measured, byte-verified goodput.

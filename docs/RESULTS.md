# Measured results in detail

## In plain English

This page explains the main speeds quoted in the [README](../README.md): what was
measured, how the data was counted, and how strong the surviving evidence is.

Three things matter most when reading it:

- **The headline speeds are for devices that are touching.** The phone lay on the laptop. One July
  experiment, near the end of the page, also tried other placements. For messages between devices
  apart on a desk see the
  [desk session](research/desk-distance-2026-11-30.md) and the
  [cold-start study](research/cold-start-matrix-2026-12-02.md), and for how long short messages take
  between two still phones the [garage study](research/garage-short-sounds-2026-12-24.md) and,
  with later changes and longer messages, the
  [quick-turns study](research/garage-quick-turns-2026-12-25.md).
- **"Goodput" counts only data that arrived correct**, divided by the whole time on the air,
  including synchronization, error correction and, where stated, the pauses between bursts. It leaves
  out setup and sending lost data again.
- **The original recordings are not in the repository.** The block counts are, with
  fingerprints of the experiment plan, run manifest and decoder, so the arithmetic can be checked but the decoding cannot be repeated from a fresh checkout.

Technical terms are explained in the [glossary](GLOSSARY.md).

## Measured results (validated over the air)

The Cyrinx 2.0 rows use **strict ordered byte-verified goodput**: a counted block
is CRC-valid *and* byte-identical to the transmitted payload at the same
scheduled position. Preambles, pilots, FEC, CRCs, and declared inter-frame gaps
are in the denominator. Historical rows retain their original byte-verification
method. In the accepted Pixel run (the first row), 375/375 decoded CRC-valid records passed
expected-set membership; the verifier retained neither record uniqueness nor
strict stream position. Every row uses the same M4 MacBook Pro.

Some shorthand used below:

| Label | Meaning |
|---|---|
| p16/sym64 | One known reference tone (a pilot) every 16 tones, and 64 data symbols per frame |
| Paired control | A slower setting run alongside the fast one, alternating, for comparison |
| Resilience gate | The pass mark set beforehand: lose no more blocks than the paired control |
| Cell | One exact placement of the devices, with its volume settings |
| Gross mean | The rate when the silence after the last frame is counted too |

| Peer / profile | Direction | Schedule class | Scheduled goodput | Verified blocks | Decoded by |
|---|---|---|---:|---:|---|
| Pixel 7a, accepted 1.x result | Mac → Pixel | 48 kHz, five frames, four 250 ms gaps | **36.571 kbps** | 375/375 expected-set checks | on-device `BulkDemod.kt` |
| Pixel 7a, Cyrinx 2.0 p16/sym64 | Mac → Pixel | same 48 kHz / five-frame / 250 ms-gap class | **65.875 kbps** (65.266–66.641) | 4,215/4,280 (98.481%) | frozen C host decoder, Pixel stereo capture |
| Pixel 7a, Cyrinx 2.0 p64/sym96 | Mac → Pixel | separate 48 kHz / five-frame / zero-gap class | **69.652 kbps** (65.731–72.641) | 6,129/6,760 (90.666%) | frozen C host decoder, Pixel stereo capture |
| Pixel 7a, library-native control | Mac → Pixel | five independent one-frame trials | **38.400 kbps** | 375/375 console aggregate | shipped C codec, 16-QAM r3/4 |
| Pixel 7a | Pixel → Mac | historical | **27.3 kbps** | 280/280 expected-set checks | `modem.py` reference |
| iPhone 17 Pro Max | Mac → iPhone | historical | **36.57 kbps** in one selected run; mean of eight runs 36.47 | 375/375 in the selected run, by position within each frame | on-device `BulkDemod.swift` |
| iPhone 17 Pro Max | iPhone → Mac | historical | **16.87 kbps** in one selected run; mean of eight runs 16.38 | 173/175 in the selected run, by position within each frame | `modem.py`; speaker usable to about 11 kHz |

Both prospective Cyrinx 2.0 campaigns completed all 16 planned runs, won all
eight paired comparisons (exact one-sided sign test, `p = 1/256`), and retained
every failure. Both also failed the predeclared resilience gate: the comparable
p16 candidate's 98.481% block success was below its paired baseline's 99.967%,
and the zero-gap p64 confirmatory candidate's 90.666% was below 99.757%. The
69.652 kbps result used different timing from the accepted 36.571 kbps
benchmark and must not be presented as a direct replacement for the
like-for-like 65.875 kbps result. Its gross mean including the stream-end pad
was 68.636 kbps.

The historical library-native result was previously labeled 39.3 kbps by
dividing 157,050 coded information bits (including CRC and fill) by a 4 s
frame. Contemporaneous console output reported 375/375 across five independent
one-frame trials; no matching machine-readable run record or raw capture was
retained. Conditional on that aggregate, five times 19,200 payload bytes over
five times 4 s is 38.400 kbps. The accounting and evidence limitations are
recorded in the
[historical correction ledger](../scratch/hw20k/evidence/historical-metric-corrections-2026-07-17/results-ledger.json).

### Evidence availability and claim boundary

The 65.875 and 69.652 kbps rows are **integrity-record evidence** in this
checkout: tracked ledgers retain aggregate outcomes and content hashes, but the
full raw PCM, execution manifests, frozen decoder binaries, and complete replay
reports are not included. Their arithmetic and object identity can be audited;
they cannot be independently replayed from a fresh public checkout. The
historical rows have weaker aggregate or expected-set records as described
above. See the [v2.0.0 release evidence limits](releases/v2.0.0.md#scope-and-limitations).

New comparative headline claims require a public replay bundle containing the
raw or losslessly equivalent inputs, frozen decoder, manifest, expected output,
and one documented replay command. Internally retained evidence may still
support release qualification when provenance and limitations are explicit,
but it does not satisfy that public-comparison gate.

### What changed in Cyrinx 2.0

The throughput increase is a bundle of PHY, receiver, and scheduling changes;
only the receiver weighting has a same-capture isolated comparison.

| Change | Purpose and evidence |
|---|---|
| CP 96 instead of the conservative CP 240 paired control (CP 768 historically) | Reduces guard overhead; CP 48 was screened and rejected as unstable. |
| 64-QAM with rate-2/3 FEC | Carries more bits while retaining more redundancy than the failed Pixel rate-3/4 and rate-5/6 profiles. |
| Pilot spacing 16 for the comparable result; 64 for the zero-gap confirmatory result | Trades pilot observations for data carriers. In separate zero-gap experiments, spacings 16, 32 and 64 gave 69.110, 68.960 and 69.652 kbps, and block success fell as pilots became sparser. The last used longer frames, so these runs do not isolate the effect of spacing. |
| Frequency-local known-pilot LLR weighting in C | On the same fresh captures, improved 3,868/4,280 legacy blocks to 4,215/4,280; all eight runs improved and none regressed. |
| Held-out-pilot mic0/MRC selection | Uses both Pixel microphones without payload, decoded-bit, or CRC leakage. The zero-gap confirmatory campaign selected MRC in 26/40 candidate frames and mic0 in 14/40. |
| Qualified Pixel route at Mac volume 50%, waveform peak 0.18 | An enabling SNR condition, not an algorithmic throughput contribution or an SPL safety rating. |
| 96-symbol frames and zero inter-frame gap | Amortize framing and scheduler idle time, but define a different measurement class. A separate 128-symbol test reached only 66.102 kbps at 89.093% block success, with chronological degradation consistent with channel drift; it was not a randomized length/gap ablation. |

The exact Pixel cell was face-up on 0.5-inch soft cloth above the MacBook left
function-key area, with the bottom microphone near the built-in left speaker,
48 kHz stereo `UNPROCESSED` capture, and the A/C enabled but cycling and
uninstrumented. SPL was not instrumented. These are route-specific bench
results, not general device guarantees. Exact denominators and content hashes
are retained in the tracked, integrity-record
[Cyrinx 2.0 Pixel evidence ledger](../scratch/hw20k/evidence/pixel7a-cyrinx2-2026-07-17/results-ledger.json).

### Other placements, July 2026

A research script (`scratch/hw20k/adaptive.py`) measured the sound path, picked a
setting to suit it, and tried a Pixel 7a in four placements around a laptop on a
stand, re-tested on 2026-07-08. After three receiver faults were fixed:

| Placement | Setting picked | Result |
|---|---|---|
| Face down on the laptop | 16-QAM | **46.915 kbps**, 225/225 blocks |
| Overhanging the keyboard well, strong echoes | QPSK, both microphones combined | **11.366 kbps**, 75/75 blocks. Neither microphone alone recovered any |
| Two places on the desk, in the shadow of the stand | Slow tone signal (MFSK) | **138 bps**, 9/9 frames |

The slow signal is not a guaranteed minimum. Before the fixes, four of the five
runs at one shadowed placement recovered nothing (0 of 3 frames each), and a Moto G on the
desk later recovered 1 of 3 and then 2 of 3 frames.

The two faster rates count data bytes over the time their frames were playing.
They leave out the measuring step before them; counting all the sound played
gives about 32.9 and 8.95 kbps, still without the computer's own waiting time.
138 bps becomes 131 bps with the silence after each frame. The
[raw log](../scratch/hw20k/data/adaptive_demo.jsonl) shows 48.0 and 11.6 kbps for
the faster rows because it counted some overhead as data; the values here were
recalculated from the data bytes. That neither microphone was enough alone is
reported in the [1.0 paper](whitepaper/cyrinx-acoustic-link.pdf); the log keeps
only the one the script chose.

Milestone history: [CHANGELOG.md](../CHANGELOG.md).

Writeups: [docs/ACOUSTIC_BULK_PHY.md](ACOUSTIC_BULK_PHY.md) (channel
measurements, modem design, the four physical-layer defects, diagnostic
methodology); [docs/IOS_HIL.md](IOS_HIL.md) (iPhone parity, `devicectl`
device control, iPhone speaker findings);
[docs/EXPERIMENTS.md](EXPERIMENTS.md) (measurement campaign + live-bench
findings); [docs/NEGATIVE_FINDINGS.md](NEGATIVE_FINDINGS.md) (dead ends
and disproved hypotheses, kept so they are never rediscovered the expensive
way); [docs/PRD_VS_AS_BUILT.md](PRD_VS_AS_BUILT.md) (original PRD vs what
was built and why they diverged). The lab notebook and reproducible harness
live in [scratch/hw20k/](../scratch/hw20k/NOTES.md).

The publication record is split deliberately. The
[Cyrinx 1.0 source](whitepaper/cyrinx-acoustic-link.tex) and
[29-page PDF](whitepaper/cyrinx-acoustic-link.pdf) remain the
pre-Cyrinx-2.0 system study, with the Moto supplement and accounting errata
through 2026-07-17. The separate
[Cyrinx 2.0 source](whitepaper/cyrinx-2-goodput.tex) and
[11-page follow-on PDF](whitepaper/cyrinx-2-goodput.pdf) document the
65.875 kbps schedule-comparable Pixel result, the isolated receiver replay,
the zero-gap frontier, route qualification, negative experiments, ultrasonic
and pleasant-audible status, evidence availability, and claim boundaries.

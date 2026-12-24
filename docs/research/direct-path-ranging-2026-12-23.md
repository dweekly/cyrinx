# Direct sound against reflections, per device pair, 2026-12-23

## In plain English

When one device hears another, the sound arrives several times: straight from the speaker, then
bounced off the desk, the monitor and the walls. The receiver and the distance estimate both need
the straight one. If a bounce is louder, a rule that picks "the loudest" or "at least a third of the
loudest" can pick the wrong one. This measures how loud the straight sound is against the loudest
bounce between a Mac, a Pixel 7a and a Moto G on one bench, how much that changes from one try to
the next, and which test sound shows it best.

**Status: method, written before any scored run.** Results are appended below it.

## Question

For each ordered pair of devices, what is the ratio of the first arrival to the strongest later
arrival, and how stable is it? Two decisions lean on it: pull request #231 accepts an arrival at
least 0.35 of the peak, a fraction chosen on the retained corpus, and issue #240 reports that
two-way ranging (which uses 0.5) returns a consistent wrong distance when the direct sound is weaker.

## Design

- One **run**: both phones record continuously while the Mac, the Pixel and the Moto each play the
  same seven sweeps once, each in its own 5-second slot. The Mac also plays an identical timing
  probe before the first slot and after the last (17 s apart), and one sweep from each speaker alone.
- **Four of the six ordered pairs.** The Mac's microphone could not be opened from the session that
  ran this (the call hung; microphone permission reads "not determined"), so the Mac only plays:
  Mac to each phone, and the phones both ways. The Pixel to Mac and Moto to Mac directions, and the
  Mac's two-way distances, are **not measured**.
- **Sweeps**: linear, the codec's preamble construction at the desk profiles' amplitude 0.5, the same
  signal on both output channels (as the link plays). `frame` 2 to 16 kHz (at 4096 samples, the
  preamble PR #231's rule sees), `wide` 300 Hz to 18 kHz, `low` 300 Hz to 5 kHz, each 4096 samples
  (85 ms) and 16384 (341 ms); and `down`, the 4096-sample frame sweep reversed, a control: an
  artefact of harmonic distortion would move or vanish. 250 ms of silence after each.
- **Volumes**: phones as found (Pixel 25 of 25, Moto 15 of 15) and lower (13 and 8), restored and
  read back. **The Mac stays at 50 % throughout**: it was found at 94 %, a shakedown lowered it, and
  this Mac's guard against changing shared audio settings then stopped both restoring and varying it.
- **Repeats**: 10 per phone volume, 20 runs. The two runs of a repeat share their transmitter and
  sweep orders; every sweep passes through every position; seed 20261223
  (`direct-path-ranging-2026-12-23-plan.json`). The ten repeats are the replication units:
  microphones, directions and sweeps inside a run are not independent.
- **Counting**: all 20 planned runs are reported. A run in which any device failed is a failure and is
  not replaced. Shakedowns are kept apart and not scored into the result.

## Scoring

1. **First arrival.** The recording is divided by the sweep's spectrum with a Hann weight over the
   band. The first arrival is the earliest local maximum within 30 ms before the strongest that
   reaches 0.10 of it and 6 times the noise just before. It is **settled** when 0.05 and 0.20 give the
   same arrival within 5 samples. A sweep is **heard** only at 26 dB over the noise and where the rest
   of its block says it should be; otherwise it is counted as not heard, not measured.
2. **Two ratios.** *First over strongest later*: the first arrival over the strongest later local peak
   within 100 ms (or none resolved). *Early group over echo*: the strongest peak in the first
   millisecond over the strongest after 2 ms. The second was added after shakedown 2, before any
   scored run, because the first millisecond holds several arrivals (two Mac speakers, the desk),
   and confusing those costs centimetres where taking a later echo costs metres.
3. **The codec's own quantity.** For PR #231's rule (absolute correlation, 0.35, 8 times the median),
   its early-over-strongest ratio, its noise test and the lag it picks, for a guard of 4096 samples
   (profiles 11 and 12) and 8192 (profile 14). This is the coarse chirp step only, not a decode.
4. **Rules compared** by lateness against the first arrival: `rangefind.py`'s (envelope, 0.5, 30 ms),
   PR #231's and the strongest peak. **Late** is over 5 cm; **took an echo** is over 1.5 ms (50 cm).
5. **Distance.** Pixel to Moto two-way. Clock rates come from the two identical Mac probes in the same
   run; the same sweep in the Mac's block checks for dropouts between them.
6. **Independent check.** The phones' own sweeps tie their clocks together, which gives how much
   farther the Mac is from the Pixel than from the Moto. That cannot exceed the phones' distance (the
   triangle inequality, 10 cm allowed). It catches an echo mistaken for the direct sound; it cannot
   catch an error of a few centimetres, and passing it does not prove the first arrival is direct.

## Review before the scored runs

GPT-6.3 Astra (Codex, read-only) said to hold the first version. Accepted: clock rates were fitted
across different sweeps, which can turn a path difference into drift (now identical probes); missing
sweeps became measurements (now a validity test); a reflection was always reported (now optional); the
ratio was not the codec's quantity (now both); guard of profile 14; amplitude; unbalanced order;
microphones summed before detection; promised checks not coded; single-speaker and reversed-sweep
controls. Not done: measuring the geometry independently (nobody is at the bench).

## What this cannot show

One room, one placement, not inspected today; repeats measure the stability of the equipment and
room, not of placement. True distances are not known. The phones' speaker-to-own-microphone distance
(2 cm) and the air temperature (20 C, about 0.2 % of distance per degree) are assumed. A first
arrival below 0.05 of the strongest would be missed by every threshold here. A coloured speaker or
microphone can put a weak precursor before the true arrival. The Moto delivers one microphone on
both channels. The Mac was at 50 %, below the 94 % it is normally left at.

## Reproduction

```sh
.venv/bin/python -m pytest scratch/garage/test_direct_path.py -q
.venv/bin/python scratch/garage/direct_path.py plan --out docs/research/direct-path-ranging-2026-12-23-plan.json
.venv/bin/python scratch/garage/direct_path.py record --plan docs/research/direct-path-ranging-2026-12-23-plan.json --dir ~/dev/cyrinx-artifacts/garage/direct-path-20261223/scored
.venv/bin/python scratch/garage/direct_path.py score ~/dev/cyrinx-artifacts/garage/direct-path-20261223/scored
```

# Link measurements in the C core

## In plain English

Before two devices pick how to talk over sound, each needs to know a few facts
about the path between them: how loud the room is, whether a recording is
clipped or broken, whether a phone's two "microphones" are really one, how
the room echoes a known test sound, how much of that echo arrives too late
for a given guard interval between symbols, how far apart two devices are, and
how far apart their sample clocks run. These used to be computed only by Python
research scripts on a laptop. They are now C functions in the library, which
take recordings the caller already has and return numbers, each with a stated
reason whenever the recording cannot support a number.

They are measurements only, with one exception that is labelled as such: a
guard-length recommendation, which is a separate, separately versioned policy
function whose threshold the caller passes in. Nothing here decides how to
transmit.

The functions are experimental (plan step C3-20a). They have been checked on
generated recordings with known answers and by replaying recordings retained
from earlier bench sessions through both the C code and the Python code it was
ported from. No new over-the-air recording was made for this work.

## What is built

All entry points are in
[`cyrinx_measure.h`](../Sources/CCyrinx/include/cyrinx/cyrinx_measure.h).
Every recording is 48 kHz PCM in a strided channel view, so mono, planar and
interleaved stereo are all accepted without copying.

| Entry point | Kind | What it returns |
|---|---|---|
| `cyrinx_measure_passive` | measurement | per channel: sample count, non-finite and clipped counts, longest clipped run, DC offset, RMS level in dBFS, peak, and the power in each caller-declared band; for two channels, their correlation, best lag, covariance and whether they carry one microphone |
| `cyrinx_measure_ess_v1_render` | waveform | the canonical sounding sweep, version 1 |
| `cyrinx_measure_sounder_create` | context | the sweep's inverse filter, made once |
| `cyrinx_measure_impulse_response` | measurement | the impulse response from a recording of the sweep, its main tap, the observation horizon the recording supports, and the noise floor of a room-tone recording processed identically |
| `cyrinx_measure_impulse_response_band` | measurement | the same within one frequency band; its peak-to-noise ratio is the band's signal-to-noise ratio |
| `cyrinx_measure_delay_spread` | measurement | the times at which the room's remaining echo energy falls 10, 15 and 20 dB below the total, each with the range of answers the recording cannot tell apart, or the reason there is none |
| `cyrinx_measure_guard_energy` | measurement | for each candidate guard, the share of the response's energy arriving after it (noise removed, and raw), and the signal-to-echo ratio of the best guard-long window |
| `cyrinx_measure_chirp_v1_render` | waveform | the ranging chirp, rising or falling, version 1 |
| `cyrinx_measure_chirp_arrivals` | measurement | the first-arrival positions of one chirp shape in a recording |
| `cyrinx_measure_two_way_range` | measurement (arithmetic) | the BeepBeep distance from the four arrival times of one pair of chirps, with the stated assumptions it rests on |
| `cyrinx_measure_beepbeep` | measurement | the distance from four arrival lists: chirps matched across the two recordings, the median over every usable pair, its spread |
| `cyrinx_measure_clock_offset` | measurement | the sample-clock offset between the sending and recording devices, from one frame of a registered profile |
| `cyrinx_measure_guard_policy` | **policy**, version 1 | the smallest candidate guard whose late share is at or below a threshold the caller supplies, or why there is none |

### Measurements and policy

| Field | Measurement or policy | Notes |
|---|---|---|
| `rms`, `rms_dbfs`, `mean`, `peak_abs` | measurement | from the samples as given, DC included in `rms` |
| `band_power`, `band_power_db` | measurement | Hann-windowed Welch spectrum, 50% overlap, scaled so a band's figure is the share of the variance in it |
| `nonfinite_count`, `clipped_count`, `longest_clipped_run` | measurement (evidence) | always filled in, whatever the validity |
| `validity` | measurement | why a figure is missing, never a figure |
| `duplication` | classification of a measurement | `residual_fraction` against the declared constant `CYRINX_MEASURE_DUPLICATE_MAX_RESIDUAL` (1e-4) |
| `clip_threshold` | caller's choice | the level at which a sample counts as clipped; the tests and parity checks use 0.99, as the Python tools warned at |
| `peak_index`, `peak_offset`, `peak_value`, `horizon_ms`, `support` | measurement | as `acquire.deconvolve` |
| `noise_power`, `peak_to_noise_db` | measurement | as `delay_spread.NoiseReference` |
| `readings[].ms`, `ms_low`, `ms_high`, `truncated`, `truncation_ms`, `fit_slope_db_per_ms` | measurement | as `delay_spread.measure`, field for field |
| `late_fraction`, `late_fraction_raw`, `signal_to_echo_db` | measurement | from the main tap; `signal_to_echo_db` as `band_spread.guard_ratio_db` |
| `guards` (240, 768, 2048, 4096, 8192 samples) | caller's choice | the default candidates, 5 to 171 ms; 768 is the registered profiles' cyclic prefix |
| `distance_m`, `spread_m`, `pairs` | measurement | as `rangefind.estimate` |
| `temperature_c`, `self_distance_a_m`, `self_distance_b_m`, `max_clock_offset_ppm` | stated assumptions | not measured; each bounds the range's accuracy, and the result echoes the speed of sound and self-distance term they imply |
| `clock_error_bound_m` | derived bound | what the stated clock bound alone could move the range |
| `ppm`, `coherence`, `effective_bin_fraction` | measurement | the clock-corrected receiver's estimate, two passes, and the evidence it rests on |
| `CYRINX_MEASURE_CLOCK_MIN_COHERENCE`, `_MIN_EFFECTIVE_BIN_FRACTION` | declared acceptance limits | below either there is no frame to measure, not a small offset |
| `max_late_fraction` | **policy input** | the threshold; nothing in the library chooses it |
| `decision`, `guard_samples` | **policy output** | `cyrinx_measure_guard_policy` version 1 |

## The sounding waveform

Version 1 is the exponential sine sweep that the research tools have used since
the start (`scratch/hw20k/freqresp.py`, `make_ess`): 60 Hz to 23.5 kHz over
6.0 s, 20 ms raised-cosine fades. The C rendering is bit-identical to the Python
one at amplitudes 0.25, 0.5 and 1.0. Its inverse filter is scaled so that a
recording through a path of unit gain gives a main tap of 1. No new waveform was
introduced.

## Delay spread and the guard policy

The delay-spread readout is `scratch/garage/delay_spread.py` ported field for
field: Schroeder backward integration from the main tap; when the room tone's
noise is not negligible (at least 0.1% of the window's energy), a straight-line
fit to the decay in 5 ms blocks and truncation where it meets the noise floor
plus 10 dB (Lundeby); and for each of -10, -15 and -20 dB either a figure with
the range of answers that small perturbations give (threshold +/-1 dB, the
noise-corrected curve, the cut point +/-10%) or a stated reason:
`UNRESOLVED_AT_HORIZON` (not reached by the declared horizon),
`WINDOW_LIMITED` (not reached in a window that was cut short),
`UNSUPPORTED_FIT` (no diffuse decay to fit) or `NOISE_LIMITED` (the decay meets
the floor at once).

The guard policy is the only decision here. Version 1 takes the candidates in
ascending order, skips any without a valid late share, and recommends the first
whose late share is at or below the caller's threshold. A recording that did not
cover its horizon gives `INSUFFICIENT_EVIDENCE`, as does a set with no valid
candidate; valid candidates that all exceed the threshold give
`NONE_MEETS_THRESHOLD`. Each call judges one microphone; for a receiver
using several, the guard must pass on every one, so take the smallest candidate
that is valid and under the threshold on all of them, or report none. Taking the
longest of the per-microphone recommendations is not the same: on one retained
recording a Pixel microphone recommended 8192 samples at 1% while the other had
1.19% of its energy late at 8192.

## Two-way range

Two devices with no shared clock each play chirps (A rising, B falling, version
1: 40 ms, 3 to 16 kHz) while both record. In its own recording each hears its
own chirp almost at once and the other's one flight time later; the difference
between the two gaps cancels both unknown start times (Peng et al., BeepBeep,
2007):

    distance = c/2 x (gap on A - gap on B) / 48000 + (self_A + self_B) / 2

`cyrinx_measure_chirp_arrivals` finds each chirp's first arrival with
`rangefind.py`'s rule: the first local maximum of the matched-filter envelope,
within 30 ms before the strongest peak, that reaches half of it, since the
direct sound can be weaker than a reflection after it.
`cyrinx_measure_beepbeep` matches chirps across the two recordings and takes the
median distance over every usable pair, as `rangefind.estimate` does. The speed
of sound (from a stated temperature), each device's speaker-to-own-microphone
distance and the clocks' offset are assumptions the caller states; they are
echoed in the result and bound its accuracy.

## Clock offset

`cyrinx_measure_clock_offset` calls the estimator the clock-corrected receiver
uses (`cyrinx_internal_clock_correct`, in the codec since #132): the slide
between the frame's two training symbols, found by search within +/-150 ppm in
two passes. It is the one entry point that also allocates through the codec's
own `malloc`, inside that estimator; a failure there is reported as an error,
not as a missing frame. Before an offset is reported the first pass must show
the frame's training: coherence between the two training symbols of at least
0.5, spread over at least a tenth of their bins. The 12 retained 2026-11-30
downlink ladder captures read coherence 0.865 to 0.999 over 0.36 to 0.50 of
their bins; a single tone has coherence 1 on a handful of bins, and white noise
spreads over the band with coherence near 0.03. Both are `NOT_APPLICABLE`.

## Refusals

A call returns an error only for misuse (a NULL pointer, a wrong structure
version, a limit exceeded) or an allocation failure, and then writes nothing.
A recording that cannot support a figure returns success with a validity state:

| State | Raised when |
|---|---|
| `INVALID_NONFINITE` | any NaN or infinite sample |
| `INVALID_TOO_SHORT` | fewer samples than one Welch segment; a sweep recording shorter than the sweep, or one whose main tap falls past its end or less than the sweep's length into it (the recording missed the sweep's start); a room tone no longer than the inverse filter |
| `INVALID_SILENT` | every sample exactly zero, as an Android capture taken with the app in the background returns |
| `INVALID_CLIPPED` | any sample at or beyond the caller's clip threshold; for a sweep recording this matters because clipping spreads distortion products the deconvolution reads as echo |
| `INVALID_NO_VARIATION` | the two channels compared, one of them constant over the samples compared: no evidence either way about the microphones |
| `NOT_APPLICABLE` | the input the figure needs was not supplied (no second channel, no room tone) |

## Limits

| Limit | Value | Why |
|---|---|---|
| sample rate | 48 kHz | the rate every recording in the project uses |
| channels | 1 or 2 | the phones measured so far expose two |
| recording length | 1,440,000 samples (30 s) | bounds the deconvolution FFT at 2^21 points; at the limit the deconvolution held 148,042,376 bytes of working memory at once on a 64-bit build |
| bands | 16, each holding at least one Welch bin centre | fixed result size; a band too narrow for the segment length would read as zero |
| Welch segment | 256 to 65,536, a power of two | |
| duplicate lag search | 256 samples | about 5 ms |
| horizon after the main tap | 96,000 samples (2 s) | |
| pre-tap window | 4,800 samples (100 ms) | |

Working memory comes from the caller's allocator, or from `malloc` when none is
given; nothing else allocates. The tests fail every allocation in turn and
check that each failure returns an error, writes nothing and leaks nothing.

## Evidence

- Generated fixtures with known answers, in `Tests/CyrinxTests/CyrinxMeasure*Tests.swift`:
  white noise at a known level, a tone in a known band, clipping, non-finite
  samples, silence, exact, scaled, inverted and delayed duplicates, correlated
  but separate microphones, interleaved against planar layouts, a three-tap
  channel recovered at its delays, a recording that ends early, room tone
  through the inverse filter, and recordings too short, clipped, broken or
  silent to deconvolve.
- Parity with the Python references on generated inputs,
  `scratch/garage/test_measure_parity.py`.
- Retained-replay parity, `scratch/garage/retained_measure.py`, run by
  `./scripts/test-research.sh --retained` (it fails if the archive is absent).
  It covers every retained sweep recording and its room tone in `selfcal-*` and `crosscal-*` (15, one
  per microphone and direction) and every two-channel phone recording in
  `rangefind-*`, `speakermatrix-*` and `crosscal-*` (25), in the local archive
  as of 2026-12-01. This is replay of recordings made in earlier sessions, not
  new over-the-air evidence. Each room tone's validity matches the one its
  samples call for (one all-zero tone is refused as silent), levels and band
  powers agree with `freqresp._welch` to within 1e-13 relative, impulse
  responses agree with `acquire.deconvolve` to within 1e-15 of the main tap with
  identical main-tap positions, window lengths and support, noise floors agree
  with `delay_spread.NoiseReference` to within 1e-13 relative, and correlation
  and differing-sample counts agree with numpy. The Moto G's three 2026-11-30
  two-channel recordings are classified as one microphone (8 to 17 of 324,000
  samples differ, by one 16-bit step); all 22 Pixel 7a recordings are
  classified as two (residual 0.12 or more against the 1e-4 threshold).
- Delay spread and guard energy on generated responses with known answers
  (`Tests/CyrinxTests/CyrinxMeasureDecayTests.swift`): an exponential decay read
  to the sample at -10, -15 and -20 dB, a two-slope decay, a discrete reflection,
  a decay truncated at a known noise floor with its slope recovered within 5%,
  crossings past the window named rather than guessed, and every refusal; and
  field-for-field parity with `delay_spread.measure` and
  `band_spread.guard_ratio_db` on every fixture kind of `test_delay_spread.py`
  (`scratch/garage/test_measure_decay_parity.py`).
- Retained replay of the same 15 measurable sweep recordings: every reading's
  state, figure and interval, the truncation decision and the signal-to-echo
  ratios agree with the Python readout to within 1e-6 ms and 1e-6 dB. Per band,
  on three links, the C core agrees with `band_spread.py` to within 0.07 ms of
  delay spread, 0.06 dB of signal-to-echo ratio and 0.004 dB of signal-to-noise
  ratio, the difference coming from where the band mask is applied. On these
  2026-11-10 and -11 desk recordings 37% to 76% of the response's energy arrives
  more than 768 samples (16 ms) after the main tap on every Mac-to-Pixel and
  Pixel-to-Mac link, against 0.9% on the Mac's own speaker-to-microphone path.
  With a 1% threshold the version-1 policy recommends 8192 samples on 7 of the
  10 Mac-to-Pixel links and none of the candidates on the other 3 and on all 4
  measurable Pixel-to-Mac links (the fifth recording was silent and refused),
  and 768 samples on the Mac's own path. These are replayed
  figures from earlier sessions, not new measurements.
- Ranging on generated recordings (`Tests/CyrinxTests/CyrinxMeasureRangeTests.swift`,
  `scratch/garage/test_measure_range_parity.py`): chirps found within half a
  sample of where they were placed; the direct sound chosen over a stronger
  reflection 1.5 ms later; the arithmetic exact; arrival lists built from a
  known 0.76 m geometry giving 0.76 m; and `test_rangefind.py`'s recordings
  (0.10 to 2.0 m; plain, with the phone's whole recording resampled onto a clock
  28 ppm fast, or with a stronger reflection) giving the same four arrival
  lists, pairs and distance as `rangefind.estimate`, and the true distance
  within 1 to 2 cm. The rendered chirp equals `rangefind.chirp` in float32.
- Clock offset on a generated frame of registered profile 2, stretched by known
  offsets, recovered within 1 ppm; noise and a tone refused
  (`CyrinxMeasureClockTests.swift`).
- Retained replay: every run and phone microphone of the four retained
  `rangefind-*` recordings (24 cases) gives the same four arrival lists, pairs
  and distance as `rangefind.estimate`; each of the six cells of the two named
  2026-11-30 downlink ladder recordings (12 cases) gives the same clock offset as
  the research decoder's correction: the Moto G 7.3 to 10.1 ppm, the Pixel 7a
  26.9 to 31.8 ppm. These are replayed recordings, not new measurements.

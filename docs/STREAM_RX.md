# Streaming receiver (C3-09)

## In plain English

The batch decoder needs a whole recording before it can find and decode a
frame. A live microphone delivers audio a few milliseconds at a time, so the C
core now has a streaming receiver: the audio callback hands it each small chunk
of samples, and a separate worker thread finds frames in the accumulated audio
and decodes them. The callback side only copies samples into a fixed-size
buffer, so it never waits, allocates memory or does signal processing. The
worker side decodes each frame with the same batch decoder, so a frame decoded
from a stream gets exactly the answer the batch decoder gives for that frame.
When audio is lost, because the worker fell behind or the platform reported a
glitch, the receiver says exactly which samples were lost and never delivers a
frame that spans the hole.

The receiver is experimental. Everything below is measured in digital tests on
generated and replayed audio, with no speaker or microphone involved. The
on-device throughput measurement that the C3-09 merge gate requires has not
been run on a phone.

## What it is

`Sources/CCyrinx/include/cyrinx/cyrinx_stream_rx.h` declares an opaque
`cyrinx_stream_rx_t` for one v2 profile (registered profiles 1 to 10, or any
profile that passes `cyrinx_profile_v2_validate`).

| Call | Side | What it does |
|---|---|---|
| `cyrinx_stream_rx_required_bytes` | any | bytes the context will allocate for a profile and config |
| `cyrinx_stream_rx_create` | exclusive | validate, allocate once, build the chirp reference and FFT plans |
| `cyrinx_stream_rx_push` | producer, real-time safe | copy interleaved PCM into the ingress ring |
| `cyrinx_stream_rx_declare_gap` | producer, real-time safe | record samples the platform lost |
| `cyrinx_stream_rx_process` | worker | move samples into history, detect chirps, decode complete frames, queue events |
| `cyrinx_stream_rx_drain` | worker | remove the oldest event with its payload and validity mask |
| `cyrinx_stream_rx_snapshot` | worker | counters, state, positions, high-water marks |
| `cyrinx_stream_rx_reset` | exclusive | back to the post-create state, generation + 1 |
| `cyrinx_stream_rx_destroy` | exclusive | free everything |

One producer thread and one worker thread may call concurrently; at most one
thread is in a producer call and at most one in a worker call at any time.
Create, reset and destroy need the context to themselves. The two sides share
only C11 atomics (single-producer/single-consumer rings with release/acquire
publication); neither side ever waits for the other. Create refuses a target
where 64-bit atomics are not lock-free.

Input is mono, or two channels interleaved with the primary first, in chunks of
any size from one sample frame up. Every sample frame has an absolute index
counted from 0 at create or reset. Dropped and declared-missing samples consume
indices, so an index always names the same instant of the input.

## Declared limits

| Limit | Value | Behavior at the limit |
|---|---|---|
| Channels (`CYRINX_STREAM_RX_MAX_CHANNELS`) | 2 | create rejects more |
| Ingress ring (`CYRINX_STREAM_RX_MAX_INGRESS_FRAMES`) | 4,194,304 sample frames; default 2 s at the profile rate | a push stores what fits and drops the rest as one overflow gap with an exact range; returns `ERR_BUSY` |
| Chunk per push (`CYRINX_STREAM_RX_MAX_CHUNK_FRAMES`) | equal to the ingress limit without loss | any size accepted; frames beyond free space are an overflow gap |
| History (`CYRINX_STREAM_RX_MAX_HISTORY_FRAMES`) | 4,194,304 per channel; minimum frame + 5,120; default minimum + 16,384 | create rejects a smaller explicit capacity; a profile whose minimum exceeds the limit is unsupported |
| Queued events (`CYRINX_STREAM_RX_MAX_QUEUED_EVENTS`) | 256; default 16 | `process` stops and returns `ERR_BUSY` until the caller drains |
| Gap records (`CYRINX_STREAM_RX_GAP_RECORDS`) | 32 | further losses merge into one pending gap, published when a record frees; ranges stay exact |
| Context bytes (`CYRINX_STREAM_RX_MAX_CONTEXT_BYTES`) | 134,217,728 (128 MiB) | create rejects a config that needs more |

The context makes exactly one allocation, at create, through the caller's
allocator if one is given. Its size is
`cyrinx_stream_rx_required_bytes` and is reported again as `context_bytes` in
the snapshot. Two kinds of memory are outside that figure: the two FFT plans of
the detector (16,384-point, created by the FFT backend at create and freed at
destroy) and the decoder's transient buffers, which `cyrinx_batch_decode_v2`
takes from the system allocator for the duration of one frame decode and frees
before it returns. Both are on the worker side only.

## How a frame is found and decoded

1. **Detection.** The worker scans chirp lags in order. Each block correlates up
   to 12,289 lags against the profile's preamble chirp with one 16,384-point
   FFT, normalized by the energy of each 4,096-sample window. A block runs once
   at least 2,048 new lags are available. Every channel is scanned; the
   earliest lag on any channel whose normalized correlation reaches the
   threshold (default 0.12, configurable in (0, 1]) starts a peak search on that
   channel. Non-finite samples are read as zero for detection only. The default
   sits below the lowest chirp correlation measured on the four retained
   November captures (0.42 and 0.33 on two Pixel desk frames that decode; 0.21
   and 0.14 on two behind-monitor controls that demodulate with no valid
   block), measured offline from the archive; those captures are not in the
   repository and not in the test suites.
2. **Peak.** Over the 512 lags from that crossing, the worker takes the argmax
   of the absolute direct correlation, the same definition and summation order
   as the batch decoder's matched filter. That lag is the frame start. A peak
   inside the nominal span of the frame just delivered is accepted only if its
   normalized correlation is at least 0.7 of that frame's chirp; otherwise it
   is treated as an echo or a data-symbol correlation and the scan moves on.
3. **Decode.** When the frame's last sample plus 256 samples of tail margin has
   arrived, the worker calls `cyrinx_batch_decode_v2` on the window from 256
   samples before the frame start to the end of the tail margin. The decoder
   repeats its own synchronization inside that window. The scan resumes 512
   samples after the peak, not at the frame's nominal end, because a
   transmission can stop early and the next frame begin inside that span. A
   decoder status other than OK or `ERR_DECODE` (it could not run) is returned
   by `process` without queuing an event, and the frame is retried.

The 0.7 rule is a heuristic and the open design question of this work: the
second automated review found a restarted transmission with a weakened
preamble that it rejects, and an echo at 0.8 of the direct path, 600 samples
late, that it accepts as a second (zero-block) frame. See "Not done".

The decode window holds the whole frame and no complete second chirp, and the
decoder's fine synchronization, channel estimate and demodulation read only
samples inside the frame. The decoder's coarse search picks the same chirp in
the window as in a batch decode of the frame whenever that chirp is the
strongest correlation in both, as it is in every capture the suites use. So
for an unmodified capture the delivered payload,
ordered block validity, selected receiver, selection reason and block count
equal those of a batch decode of the same frame. The event's
`clipping_evidence` and `nonfinite_evidence` count the decode window, not the
frame, and are not part of that equality.

## Discontinuities and reacquisition

A gap comes from an ingress overflow (`CYRINX_STREAM_RX_GAP_OVERFLOW`) or from
`cyrinx_stream_rx_declare_gap` (`CYRINX_STREAM_RX_GAP_DECLARED`). The worker
handles it in stream order:

- a frame whose samples, tail margin aside, all precede the gap is decoded
  first, with the window cut at the gap;
- a frame or peak search still pending is abandoned (`frames_abandoned`);
- a GAP event with the exact `[gap_start_sample, gap_end_sample)` range is
  queued;
- history restarts at the gap's end, `reacquiring` becomes 1 and
  `reacquire_from_sample` records where.

`reacquiring` returns to 0 when a frame starting at or after that sample is
delivered. The reacquisition condition is sample-indexed: the first frame whose
complete preamble begins after a discontinuity is delivered. The fault suite
tests it for a declared gap inside a frame, a gap that cuts only a tail margin,
and an overflow.

A duplicated or zeroed chunk is not a discontinuity the receiver can see. The
frames after it are delivered at their shifted indices; the frame containing it
decodes whatever its samples allow.

## Real-time proof

The producer calls are covered three ways, following the gate specification's
real-time-path mechanism:

- **Guarded entry points.** For the whole of `push` and `declare_gap` the
  context holds an "inside a producer call" flag and the calling thread's
  identity (`pthread_self`). Allocation, deallocation, the detector's FFTs, the
  correlations and the decode all check both on entry and record a violation
  (`realtime_violations`, with the first site) in the snapshot when they run
  inside a producer call on that thread; the worker on its own thread does not
  match. Test suites assert zero after every schedule, including overflow and
  gap paths. The marker is not thread-local storage: compiled for Android API
  26, a `_Thread_local` variable calls `__emutls_get_address`, which allocates
  on a thread's first use. With the per-context marker, the object file
  compiled for all four Android ABIs references neither emulated TLS nor
  `__atomic_*` library calls.
- **Negative controls.** Internal fault injection
  (`cyrinx_stream_rx_internal.h`, reached only by the `CStreamRxDiagnostics`
  test target) makes `push` perform one allocation, one correlation or one FFT
  through those same entry points. Each must be recorded at its own site, and
  the counting allocator must see the injected allocation.
- **Static audit.** The producer code sits between `BEGIN REAL-TIME PRODUCER
  PATH` and `END REAL-TIME PRODUCER PATH` markers in `cyrinx_stream_rx.c`. A
  test extracts that region and fails on any call outside an allowlist of the
  region's own functions, C11 atomic operations and the fault-injection hook.
  Its negative controls splice `malloc`, `free`, a mutex lock, `fprintf`, an
  FFT and a detector call into the region, and each must be flagged.

The library has no logging and no application callbacks, so there is nothing
of either kind to guard.

## Tests

Four Swift Testing suites, all digital and deterministic:

- `CyrinxStreamRXEquivalenceTests`: whole capture in one push for profiles 1 to
  10 in mono and two channels; one-sample pushes; splits on both sides of the
  chirp start and end, guard end, first cyclic prefix, symbol ends, frame end
  and tail margin; 32 seeded chunk schedules round-robin over the 20
  profile/layout pairs with zero-length pushes and extra process and drain
  calls; zero-gap frames; inserted silence; the retained profile 8 replay
  fixture, plain and with periodic dropout; the retained two-microphone golden
  capture, which the batch decoder recovers with maximal-ratio combining; a
  frame too faint on the primary microphone to detect there; a lone or cut-off
  chirp before a frame; a frame cut short and followed at once by another; a
  NaN inside a chirp; and producer index limits.
- `CyrinxStreamRXFaultTests`: declared gaps, overflow with an exact dropped
  range, exhausted gap records, duplicated chunks, a full event queue.
- `CyrinxStreamRXSoakTests`: a 1,000-frame continuous replay (half back to
  back, half after up to 3,000 samples of silence) with no duplicate, missing or
  reordered delivery, exactly one allocation of the declared size for the whole
  run, high-water marks within capacity; reset from every worker state.
- `CyrinxStreamRXRealtimeTests`: the real-time proof above, a producer thread
  running concurrently with the worker, and argument validation.

The default soak uses profile 8 cut to two data symbols and restamped (14,720
samples per frame) so it runs in seconds under the sanitizers. Setting
`CYRINX_STREAM_RX_SOAK_PROFILE=3` runs the same soak on registered profile 3;
on 2026-11-30, before the review fixes, that run (1,000 frames, about 51
minutes of audio, debug build)
passed in 197 s.

## Measured throughput on a Mac

`swift run -c release cyrinx-stream-rx-bench` streams generated frames through
the receiver in 480-sample chunks (10 ms at 48 kHz), runs the worker after
every chunk, and divides the audio duration by the thread's CPU time. On an
Apple M4 Max running macOS 26.7.3, five runs of 40 frames each, on
2026-12-01 with the code in this document:

| Profile | Channels | Median real-time factor | Frames per CPU second |
|---|---|---|---|
| 3 | 1 | 39.5x | 12.7 |
| 3 | 2 | 38.0x | 12.2 |
| 1 | 1 | 63.9x | 15.5 |
| 9 | 2 | 36.5x | 8.0 |

Push took 0.09 to 0.15 percent of that CPU time, including the clock reads
around it. With 64-sample chunks (20 frames), profile 3 measured 38.8x. These are
digital-input measurements of the receive path only; they say nothing about an
acoustic link, and the Pixel 7a measurement the merge gate names has not been
made.

## Not done

- Pixel 7a throughput with CPU and allocation traces (merge-gate item; needs
  the C3-07 NDK runner and the hardware).
- Clock-skewed chunks and caller-supplied timestamps: indices are sample counts
  only.
- The nightly tier's 1,000 seeded schedules and integration with the C3-08
  conformance manifest and report; the pull-request tier's 32 schedules run.
- The decoder's transient allocations are not routed through the caller's
  allocator; the worker does not return to a hooked baseline for them because
  they never pass through the hook.
- Reacquisition after a discontinuity is tested on generated audio, not on
  captures with a real route glitch.
- Open findings of the second automated review (2026-12-01), which asked for a
  design decision before merge: telling a restarted transmission from a room
  echo (the 0.7 rule above rejects a restart with a weakened preamble and
  accepts a strong late echo); choosing the stereo peak when the second
  microphone triggers first and the primary is delayed, which cut a frame the
  batch decoder recovers; and readiness checks that add to absolute indices and
  can wrap after a gap that ends at the largest index.
- The four retained November captures are not in the test suites.

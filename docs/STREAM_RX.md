# Streaming receiver (C3-09)

## In plain English

The batch decoder needs a whole recording before it can find and decode a
frame. A live microphone delivers audio a few milliseconds at a time, so the C
core now has a streaming receiver: the audio callback hands it each small chunk
of samples, and a separate worker thread finds frames in the accumulated audio
and decodes them. The callback side only copies samples into a fixed-size
buffer, so it never waits, allocates memory or does signal processing. The
worker gives the batch decoder a short window around each detected frame. Its
result is the batch result for those samples, which can differ from decoding
the frame alone.
When audio is lost, because the worker fell behind or the platform reported a
glitch, the receiver says exactly which samples were lost and never delivers a
frame that spans the hole.

The receiver is experimental. The speed and memory figures below used
generated or recorded audio, with no speaker or microphone involved. Fed from a
file on the phone, it processed at least 22.7 seconds of audio per second of
processor time on a Pixel 7a and 14.2 on a Moto G (2026). By the clock on the
wall, file reading included, the slowest settings' typical figures were 20.4
and 13.1 ([measurements](research/gate-evidence-2026-12-01.md)). It has also decoded live
sound, in the [cold-start study](research/cold-start-matrix-2026-12-02.md).

"C3-09" is this module's step in the [3.0 plan](CYRINX_3_PLAN.md). The step is
not finished: the decoder still allocates memory in a way its rules forbid
(issue #186).

## What it is

`Sources/CCyrinx/include/cyrinx/cyrinx_stream_rx.h` declares an opaque
`cyrinx_stream_rx_t` for one v2 profile (registered profiles 1 to 18, or any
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
| History (`CYRINX_STREAM_RX_MAX_HISTORY_FRAMES`) | 4,194,304 per channel; minimum frame + 6,400; default minimum + 16,384 | create rejects a smaller explicit capacity; a profile whose minimum exceeds the limit is unsupported |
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
before it returns: 65 to 169 allocations and 28 to 54 MiB per frame on a Mac
(gate evidence of 2026-12-01, PR #173), against a declared context of 1.8 to
3.8 MiB. Both are on the worker side only. This does not meet the C3-09 rule
that the worker allocates only through the configured allocator (issue #186).

## How a frame is found and decoded

1. **Detection.** The worker scans chirp lags in order. Each block correlates up
   to 12,289 lags against the profile's preamble chirp with one 16,384-point
   FFT, normalized by the energy of each 4,096-sample window (a sliding sum, summed afresh every 1,024 lags and whenever it drops below a millionth of the last fresh sum, so a quiet frame right after loud audio keeps its energy). A block runs once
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
   as the batch decoder's matched filter. That lag is the frame start. When the
   crossing was on the second channel, the worker repeats the search on the
   primary from 768 samples before the crossing to 512 after the secondary's
   peak; if the primary's chirp correlation there reaches the threshold, its
   peak becomes the frame start, because the batch decoder synchronizes on the
   primary. Without this, a primary arriving 320 samples after the secondary
   fell outside the decode window. If the primary does not confirm the chirp,
   the frame keeps the secondary's peak and is decoded with 512 more samples of
   lead, so a weak primary chirp that came earlier is still in the window, and
   with 512 more samples of tail, since the primary's frame can also end later
   than the secondary peak predicts. In stereo the worker keeps the extra 512
   samples of history while it is still searching, so compaction cannot drop
   the start of a primary chirp the secondary has not yet triggered on.
3. **Decode.** When the frame's last sample plus 512 samples of tail margin has
   arrived, the worker calls `cyrinx_batch_decode_v2` on the window from 256
   samples (768 for an unconfirmed secondary peak) before the frame start to
   the end of the tail margin. The tail covers the decoder's fine
   synchronization, which finds the training symbol up to 400 samples from
   where the chirp places it. The decoder repeats its own synchronization
   inside that window. The scan resumes 512 samples after the peak (64 after a
   decode with no valid block, just past the chirp's main correlation lobe),
   not at the frame's nominal end, because a transmission can stop early and
   the next frame begin inside that span. It never resumes at or before the
   lag that triggered the candidate (64 past it when the peak lies behind it),
   so the scan position strictly increases with every candidate and the worker
   cannot re-trigger on the same audio. A candidate anchored at a delivered
   frame's own start goes through the duplicate check like any other candidate
   inside that frame. A decoder status other than OK or
   `ERR_DECODE` (it could not run) is returned by `process` without queuing an
   event, and the frame is retried.

**Restart or echo.** A chirp found after a delivered frame's start and more
than 256 samples before that frame's nominal end is either a transmission that
restarted before the previous one finished or a reflection of the previous one.
Correlation strength cannot tell them apart: a restart can have a damaged
preamble and an echo can be nearly as strong as the direct path. So such a
chirp is decoded on trial and delivered only if its own decode yields at least
one CRC-valid block. Otherwise nothing is queued and the snapshot's
`suppressed_candidates` counts it. A chirp outside every delivered frame's
span is delivered whatever its decode yields, including zero valid blocks, so
a frame the channel destroyed is still reported. This rule is the second
automated review's recommended option; David delegated judgement on reviewer
comments on 2026-12-01, and the landing agent recorded it as the decision.
Known limit (issue #192): when a reflection is stronger than the direct path
and the direct-path decode fails, the failed frame is reported before the
stronger chirp is considered, so one transmission gives a failed FRAME event
and then a valid one.

**Several profiles at once.** Inside the library, one receiver can listen for
up to four profiles that begin with the same chirp
(`cyrinx_internal_stream_rx_create_shapes`; the public call takes one). A
located frame is decoded as the shortest of them as soon as that much audio is
in. If no block passes its CRC, it is decoded as the next longer one when that
much is in, and so on, so each frame is reported at its own length and the
event's `profile_id` says which profile it was. That holds for a frame with at
least one valid block; one of which nothing could be read is reported once, as
the longest profile, and only when that length is in: until then the receiver
cannot know that nothing longer was coming. If a readable frame that began
inside that span has been reported by then, the unreadable one is not reported
at all. One that began so late in the span that it is still coming in does not
prevent the report. Nor does an unreadable frame hide what begins inside its
span: the live link's carrier sensing still counts such a chirp as a sound that
is coming in, also when a gap in the recording ends the attempt to read it. A
chirp inside a frame that was read counts only if something in it can be read.
Events come in the order in which frames are settled, so of
two that overlap the later one can come first.

A frame that waits for a longer length does not stop the search. It goes on a
list of at most 16, the quietest chirp dropping out when that is full, and the
receiver goes on looking behind it. So neither an echo nor an unreadable chirp
delays the next frame by more than a decode takes, and a sender may cut one
frame off and start another, louder or quieter. What is decoded next depends
on positions in the stream only: the decode that is due first goes first, and
the search is held back to a fixed distance from it. Pushing the same audio in
pieces of any size therefore gives the same events in the same order, as long
as nothing overflows. One rare case is left, as in the receiver for one
profile: a chirp exactly on the detection threshold. Audio is searched up to a
gap: a frame that a gap cuts off right after its chirp cannot be read, but the
live link has to keep silent while the rest of it is sent.

A chirp just after a frame's own (within its preamble) is dropped as its echo
if every block of that frame was valid. Two devices that send less than 0.17 s
apart, each heard by one microphone, can lose the second frame that way. After
one that was read in part it is decoded too, because another microphone may hold
a cleaner copy.

The caller can mark profiles whose frames are to be decoded again with the
echo-following receiver (`docs/DESK_PROFILES.md`) when their own leaves blocks
missing. If some blocks were read, that happens at once. If none was, it may
not be a frame of this profile at all, and trying would waste a second or more
of processor time. So the receiver first compares the audio with itself one
transform length later. A guard interval repeats its symbol's end, so in a frame
of this profile that agrees inside the guard intervals and not outside them; in
one with other guard intervals it agrees as much outside as inside. In a
receiver for several profiles, a shorter frame may also be the start of a longer
one. There the receiver also listens whether the sound goes on: whether, where
a longer profile would have its next guard interval, the audio repeats itself
with at least 0.15 of the power of the frame's first guard, and only after the
transform length, as a steady tone does not. It tries only if not. Any
profile can be marked, but of two that are both shorter than a third, the longer
must last long enough to hear, before it is tried, whether the sound ended with
the shorter. The live link marks 14 and 17, the sturdy sounds phones send to each
other, and not the dense 16.

A live link's audio waits while a frame is decoded, so here the echo-following
receiver goes on from what the profile's own gave, with a fixed amount of work:
55 estimates of the channel over a frame of profile 14, both microphones
together, with one search for a starting point for the two. It then keeps the
blocks it has. A decode of a recording has no
such limit.

A wrong guess never costs a frame that the profile's own receiver reads, but it
can cost one that only echo-following would. Known cases: a tone louder than the
frame, a frame that starts inside the nominal length of one that was broken off,
and a quieter frame that starts inside a louder one tried in vain. When the
audio itself stops after a frame, the second try waits until more arrives or a
gap is declared.

**Copies of a block.** A receiver can be given a store
(`cyrinx_internal_stream_rx_set_store`; the live link does so). It then keeps
what it heard of each block that fails its CRC, and adds it up with the next
copy of the same block (`cyrinx_bulk_combine.c`). The link sends lost blocks
again anyway, and fills a frame that has room to spare with copies of its
blocks, so nothing changes on the air. The next copy is usually at another place
in the frame, where the scrambler differs, and can be in a frame of another
profile. The code is linear, so the scrambler's part can be taken out. Nothing
tells the receiver which blocks are copies: it compares what it heard of
them, and two copies agree over thousands of coded bits. The store holds 64
blocks, 267 KB, and drops the oldest.

What can go wrong: two blocks with nearly equal bytes, such as two of a run of
zeros, agree as well. Their CRCs differ, so the receiver looks at that part
separately, but in much noise it cannot always tell. The sum of two different
blocks is usually unreadable, and after 12 sounds it is started again. It can
also read as the one of the two that was heard better: a block that was really
sent, with its own header and CRC, but at the other one's place or in an earlier
frame. A mixture that was never sent would have to match a 32-bit CRC. That is
as unlikely as for noise unless the CRC was hardly heard, and the session engine
checks the finished message once more. So this is for callers that go by a
block's header, as the session engine does. A block read this way has validity 2
instead of 1, and the live link does not ask it whether the frame was its own.
A sound that is found twice, for example by its echo, is not added to itself,
and what has had no copy for 60 seconds is no longer used. A copy that is read
by itself later is reported even if nothing else about it is new. A block that was read never
changes.

One valid block names the profile, so the profiles must be ones that cannot be
read as each other: guard intervals at least 1,024 samples apart, or equal ones
with a different modulation, code rate or number of symbols, all with the same
transform size and each with its own number. The receiver refuses others. The buffers are sized for the longest frame and the largest
payload. The extra cost is one failed decode for each profile shorter than the
frame, and for an echo or an unreadable chirp up to one for each profile.

**Duplicates.** A valid block alone does not make a new frame. On 2026-12-01 a
Pixel 7a decoding desk profile 12 on the device at 63 cm (a 4,096-sample cyclic
prefix and the clock-corrected receiver, on an integration branch) delivered
four frames for three sent: the fourth started 735 samples after the third, a
reflection, and 15 of its 42 blocks were CRC-valid. Those blocks necessarily
carried the third frame's bytes. So a candidate inside a delivered frame's
span is a duplicate when every one of its valid blocks (at least one) was also
valid in that frame and carries the same 256 bytes: nothing is queued and the
snapshot's `suppressed_duplicates` counts it. The bytes compared are the
decoder's output, after descrambling on a scrambled profile. A candidate with
any valid block the delivered frame lacked is delivered, so no recovered data
is discarded; the cost is that a reflection of a partly decoded frame can be
reported as a second frame. (An earlier form of this rule compared only the
blocks valid in both, and the landing review showed it discarding a restart
whose last byte had changed: 15 of 75 blocks kept, 75 recoverable.) A restart
carrying a different payload is delivered. A retransmission of the same
payload that recovers nothing new is a duplicate. Merging a candidate's new
blocks into the delivered frame instead of delivering it is not implemented.

Tests: a frame cut 512 samples short followed at once by one whose first 3,072
chirp samples are zero (delivered, all 107 blocks, batch decision); one frame
plus a 0.8-gain reflection 600 samples late on profiles 1 (cyclic prefix 768)
and 8 (96) (one frame, batch decision, at least one suppressed candidate); a
0.9-gain reflection 735 samples late with the direct path blocked after the
preamble, on profiles 1 and 6 (unscrambled and scrambled) cut to an 8,192-point
FFT with a 4,096-sample prefix, where both the frame and the reflection decode
(one frame, one suppressed duplicate); a frame cut off and the same payload
sent again at once on profiles 3 and 8 (the cut-off frame still decodes every
block, so the payload is delivered once, every delivered valid block correct);
a restart with a different payload (delivered); and the review's reproduction,
a profile 1 frame cut at 162,000 samples and then sent in full at lower gain
with its last byte changed (both delivered, the second with the batch
decision; it fails on the earlier form of the rule). With the duplicate check disabled, the 735-sample test delivers a
second frame on both profiles and the retransmission test fails on profile 8.
With the suppression disabled, the 600-sample reflection test fails on both
profiles.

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

Two exceptions are known, both reproduced by the landing review and deferred
to issue #192 because the fix belongs in the batch decoder: a strong transient
inside the tail margin (one full-scale sample 100 samples after a frame scaled
to 0.001) wins the decoder's second coarse search, and the frame decodes no
block although the frame alone decodes all of them; and on a clock-corrected
profile the resampling grid starts at the decode window rather than the
recording, which at very low signal-to-noise ratio changed 9 recovered blocks
of 32 into 8. The guarantee is therefore the narrower one in the header: the
delivered frame carries what the batch decoder returns for the decode window. The event's frame start is the chirp the worker
detected; when the decoder synchronized on a stronger chirp later in the same
window (a transmission cut off after part of its chirp and restarted at once),
the payload is the restart's but the start sample is the cut-off chirp's
(issue #203).

## Discontinuities and reacquisition

A gap comes from an ingress overflow (`CYRINX_STREAM_RX_GAP_OVERFLOW`) or from
`cyrinx_stream_rx_declare_gap` (`CYRINX_STREAM_RX_GAP_DECLARED`). The worker
handles it in stream order:

- a frame whose samples, tail margin aside, all precede the gap is decoded
  first, with the window cut at the gap;
- a frame that falls short of its nominal length, but whose decode window still
  holds that many samples, is tried as well. That is a whole frame when the
  sender's clock runs fast, or when the peak came from a microphone that heard
  it later. It is delivered if at least one block passes its checksum, and its
  end sample is then the gap's start;
- any other frame or peak search still pending is abandoned
  (`frames_abandoned`);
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

Five Swift Testing suites, all digital and deterministic:

- `CyrinxStreamRXEquivalenceTests`: whole capture in one push for profiles 1 to
  16 in mono and two channels; one-sample pushes; splits on both sides of the
  chirp start and end, guard end, first cyclic prefix, symbol ends, frame end
  and tail margin; 36 seeded chunk schedules, one for each of the 36
  profile/layout pairs, with zero-length pushes and extra process and drain
  calls; zero-gap frames; inserted silence; the retained profile 8 replay
  fixture, plain and with periodic dropout; the retained two-microphone golden
  capture, which the batch decoder recovers with maximal-ratio combining; a
  frame too faint on the primary microphone to detect there; a lone or cut-off
  chirp before a frame; a frame cut short and followed at once by another; a
  NaN inside a chirp; a restart with a weakened preamble; a 0.8-gain reflection
  600 samples late on profiles 1 and 8; the primary microphone 320 samples
  behind the secondary; the primary's chirp weak under a tone with the
  secondary 320 samples later; training 320 samples late; a cut-off chirp then
  a quiet frame 450 samples later; a secondary carrying a delivered frame 520
  to 700 samples late (the scan must still advance); scan progress over 12
  seeded stereo delays; and producer and worker index limits.
- `CyrinxStreamRXFaultTests`: declared gaps, overflow with an exact dropped
  range, exhausted gap records, duplicated chunks, a full event queue.
- `CyrinxStreamRXShapesTests`: four profiles in one receiver, in mixed order
  with and without silence between them, each reported at its own length; the
  echo of a short frame, also with another frame close behind it; an unreadable
  frame, alone and followed by a readable one; a frame cut off by a quieter
  one; gaps; seeded mixtures of all these pushed in pieces of four sizes; and
  refusal of profiles that begin differently or could be mistaken for each
  other.
- `CyrinxStreamRXCopiesTests`: noisy frames whose blocks come again in another
  order, in one frame, or in a frame of another profile are read by adding up,
  and hardly or not without it; different blocks, and a frame's echo, change nothing.
- `CyrinxStreamRXSoakTests`: a 1,000-frame continuous replay (half back to
  back, half after up to 3,000 samples of silence) with no duplicate, missing or
  reordered delivery, exactly one allocation of the declared size for the whole
  run, high-water marks within capacity; reset from every worker state.
- `CyrinxStreamRXRealtimeTests`: the real-time proof above, a producer thread
  running concurrently with the worker, a producer declaring gaps and pushing
  for one second while the worker processes and takes snapshots (no snapshot
  may show the worker past the producer; before the producer position was
  published ahead of the data, about 1 in 20,000 did), and argument validation.

The default soak uses profile 8 cut to two data symbols and restamped (14,720
samples per frame) so it runs in seconds under the sanitizers. Setting
`CYRINX_STREAM_RX_SOAK_PROFILE=3` runs the same soak on registered profile 3;
on 2026-12-01, on the code in this document, that run (1,000 frames, about 51
minutes of audio, debug build) passed in 198 s.

## Measured throughput on a Mac

`swift run -c release cyrinx-stream-rx-bench` streams generated frames through
the receiver in 480-sample chunks (10 ms at 48 kHz), runs the worker after
every chunk, and divides the audio duration by the thread's CPU time. On an
Apple M4 Max running macOS 26.7.3, five runs of 40 frames each, on
2026-12-01 with the code in this document:

| Profile | Channels | Median real-time factor | Frames per CPU second |
|---|---|---|---|
| 3 | 1 | 41.0x | 13.2 |
| 3 | 2 | 39.1x | 12.6 |
| 1 | 1 | 66.0x | 16.3 |
| 9 | 2 | 37.2x | 8.2 |

Push took 0.09 to 0.20 percent of that CPU time, including the clock reads
around it. With 64-sample chunks (20 frames), profile 3 measured 40.7x. These are
digital-input measurements of the receive path only; they say nothing about an
acoustic link. A later and larger set, on the Mac and both phones, is in the
[gate evidence report](research/gate-evidence-2026-12-01.md).

## Not done

- Clock skew between the two devices, and caller-supplied timestamps: indices
  are receiver sample counts only, and no test feeds skewed audio. What it
  would take: the clock-corrected receiver (`CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1`,
  used by profiles 11 to 18) estimates and removes the
  offset inside each batch decode, and this receiver decodes every frame
  through `cyrinx_batch_decode_v2`, so a profile that selects it gets per-frame
  correction with no change here. The receiver's own parts are skew-tolerant
  by margin rather than by design: at the decoder's +/-150 ppm search bound, a
  147,648-sample frame (profile 3) stretches or shrinks by about 22 samples,
  inside the 512-sample tail margin, and the 4,096-sample chirp drifts by under
  one sample, which the correlation peak absorbs. Still needed: a test suite
  that resamples generated frames by a known offset (for example +/-100 ppm)
  and checks frame starts and decisions against batch on the same resampled
  audio; the equivalence suite, which covers profiles 1 to 18, extended to the
  registered clock-corrected profiles 11 to 18; and, for long sessions, a running offset
  estimate across frames so frame indices can be mapped to the sender's clock
  and the tail margin sized from the measured offset rather than a constant.
- The nightly tier's 1,000 seeded schedules and integration with the C3-08
  conformance manifest and report; the pull-request tier's 32 schedules run.
- The decoder's transient allocations (28 to 54 MiB per frame on a Mac) and
  the detector's FFT plans are not routed through the caller's allocator; the
  worker does not return to a hooked baseline for them because they never pass
  through the hook (issue #186).
- Reacquisition after a discontinuity is tested on generated audio, not on
  captures with a real route glitch.
- A failed frame reported ahead of a stronger reflection that decodes (issue
  #192).
- The differences from decoding a frame alone listed above: a strong transient
  in the tail margin and the clock-correction grid (issue #192), and frame-start
  attribution after a restart inside the window (issue #203).
- An over-the-air test aimed at the current duplicate rule: the one duplicate
  examined (above) came before it, and the reflection tests are synthetic.
- The four retained November captures are not in the test suites.

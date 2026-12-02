# Gate evidence, 2026-12-01: streaming speed, render cost and desk-air replay fixtures

## In plain English

Three of the 3.0 plan's checks were waiting on measurements rather than new code. This note
records those measurements.

- **Receiving fast enough (C3-09).** The plan asks that the streaming receiver turn audio into
  decoded frames at least four times faster than the audio plays, on a Mac and on a Pixel 7a,
  with records of processor time and memory allocation kept. Fed from generated audio in
  memory or from a file, with no speaker or microphone involved, the slowest of ten runs was
  36.0 times real time on the Mac, 22.7 on the Pixel 7a and 14.2 on the Moto G (2026), across
  four profiles in mono and stereo. A thousand frames in a row went through on each device
  with none lost, repeated or out of order, and memory stopped growing after the first few
  hundred frames. The receiver's audio-callback side made no allocator call that the
  instrumentation could see: none at all on the Mac, and none from the C core or its Android
  binding on the phones, where the counter does not see the Java runtime and audio came from a
  file rather than a live callback. The decoding side allocates and frees 28 to 54 MiB per
  frame through the system allocator, which the plan's memory rule does not allow for; that is
  recorded below as not met.
- **Sending fast enough (C3-10).** Filling one audio buffer typically took 42 ns on the Mac
  and 4 to 6 microseconds on the phones, against 5 to 11 ms of audio per buffer, over 1,000
  messages, with no allocator call seen (on the phones, none from the C core or its binding).
  The plan's deadline rule looks at the single slowest buffer, and that varied from run to run
  far more than the typical cost did, which suggests scheduling rather than the code (not
  verified): on the Mac it was 0.6 percent of the buffer's time in one run and 85 percent in
  another, and on the Pixel 7a at most 30 percent. On the Moto G, in two of three runs, at
  least one buffer in 394,200 took about twice its 10 ms budget (20.7 and 23.6 ms); the cause
  was not found. This was measured by writing into a buffer that is thrown away, not into a
  sound card, so it shows how much work rendering costs, not whether a live audio callback
  keeps its deadline.
- **Recordings of the desk test as fixtures.** The over-the-air recordings of desk profiles 11,
  12 and 13 from the night's screen are now replay cases: one control frame and one record
  frame per profile per phone, twelve in all. C, Swift and the Android binding decode every one
  identically, with both FFT implementations and on both phones. The recordings stay in the
  local archive; the repository holds their hashes.

Everything here is digital or replayed evidence. None of it is a live audio measurement or a
new over-the-air run.

## Evidence classes

Following the gate specification's shared rule 1:

| Measurement | Class | What it is not |
|---|---|---|
| Receiver throughput, Mac | digital (generated frames, in memory) | not file I/O, not audio |
| Receiver throughput and soak, phones | replay, file-fed (generated frames pushed as a float32 file through the same JNI path the microphone uses) | not over the air, not a live capture |
| Render cost, Mac and phones | digital render to a null sink | not a live audio callback or `AudioTrack` |
| Desk-air fixtures | retained replay of over-the-air captures | not a new over-the-air run |

## Source, devices and builds

- Mac runs: revision `d9ee68c` (this branch, clean tree), Apple M4 Max, macOS 26.7.3 (25G342),
  Swift 6.4.2, release build (`swift build -c release`). The Mac was shared with other agents'
  builds and tests: one-minute load average 20 at the start and 24 at the end (16 cores). An
  earlier run of the same matrix at `d246435`, before the review fixes, is kept in
  `mac-d246435/`; its figures are quoted where they differ. Throughput is
  divided by the measuring thread's own CPU time, which other load does not add to, but cache
  and frequency effects remain.
- Phone runs: revision `a5fe7dc` for the receiver matrix and the first soak and render runs;
  `065e4e7` for the repeated soak and render runs (the change between them is in the host
  script only, below). The debug APK built from `a5fe7dc`
  (SHA-256 `fe3e1119…c352ff`, kept beside the results) was installed over the existing app on
  both phones. The C core in it is compiled `-O2` as in every build type of `cyrinx-audio`,
  plus the debug-only allocation counter described below; the Kotlin code is a debug build.
  The gate specification asks for release builds; the native code that does the work is
  compiled the same way in both, but no release APK was measured. The `apk_last_update` field
  in `check-a5fe7dc.json` was read before that run's install and names the previous APK
  (06:01:39); the install it then made is the one `check-065e4e7-soak-render.json` records
  (06:03:26). The script now reads the identity after installing.
  After the review fixes, a short run of every phone part at `d9ee68c` with a freshly built
  and installed APK (`android/smoke-d9ee68c/`) exercised the stricter checks: complete
  allocation reports on every run, 0 capture-thread and writer-thread allocator calls, and the
  4x, delivery and deadline checks passing.
  - Pixel 7a `38291JEHN00306`: `google/lynx/lynx:17/CP3A.261005.002.A1/16269273:user/release-keys`,
    Google GS201, arm64-v8a.
  - Moto G (2026) `ZT4226T9HB`: `motorola/nevada_g_sysu/utah:16/W1WNS36.18-114-3-2-1-1-1/bb91ee-4dbad:user/release-keys`,
    MediaTek MT6835, arm64-v8a.
- Every phone run took the bench audio lock (`scratch/hw20k/harness.py`) and played and
  recorded nothing. Before every timed run the script recorded the processes using at least
  10 percent of a core over half a second. Another agent's chat app
  (`com.dweekly.cyrinx.chat.app`) was busy before two Moto G profile-3 mono runs (180 and 98
  percent of a core; those runs measured 16.9x and 16.8x against a median of 17.1x). Otherwise
  the list holds system processes: on the Pixel the system UI and the sensor HAL before most
  runs, and `system_server` at up to 112 percent before one.
  Thermal status was 0 (none) before and after every phone run.
- Results are in the local archive, `~/dev/cyrinx-artifacts/gate-evidence-20261201/`: `mac/`
  (one JSON per configuration, the console log, machine identity, the Time Profiler trace and
  its summary) and `android/` (the reports, console logs and the APK). The repository does not
  track result JSON under `artifacts/`, so none is committed.

## Commands

```sh
# Mac: receiver matrix, 1,000-frame soak, render matrix, Time Profiler trace
scripts/gate-evidence-mac.sh ~/dev/cyrinx-artifacts/gate-evidence-20261201/mac

# Phones: receiver matrix, soak and render (file-fed and null sink; takes the bench lock)
.venv/bin/python scripts/check-android-stream.py --serial 38291JEHN00306 --serial ZT4226T9HB --install \
    --parts gatebench,soak,render --bench-profile 3 --bench-profile 9 --bench-profile 12 --bench-profile 14 \
    --bench-frames 10 --gate-runs 10 --soak-profile 12 --soak-frames 1000 \
    --render-profile 12 --render-messages 1000 \
    --report ~/dev/cyrinx-artifacts/gate-evidence-20261201/android/check-REVISION.json

# The tables below, from those files
.venv/bin/python scripts/gate-evidence-tables.py ~/dev/cyrinx-artifacts/gate-evidence-20261201

# Replay fixtures
.venv/bin/python scratch/garage/desk_air_replay_fixtures.py verify
.venv/bin/python scripts/check-batch-replay.py
.venv/bin/python scripts/check-batch-replay.py --android 38291JEHN00306 --android ZT4226T9HB
```

## How each number is defined

- **Real-time factor (RTF):** seconds of audio divided by the CPU time of the thread that runs
  the receiver's worker (detection, decode, drain, snapshot). On the Mac the bench's one thread
  also pushes; push took 0.1 to 0.5 percent of it. The Mac's median is the median of the ten
  CPU times (the mean of the two middle ones). On the phones it is the app's
  `cyrinx-rx-worker` thread (`Debug.threadCpuTimeNanos`); the capture thread that reads the
  file and pushes is separate. "Wall RTF" on the phones divides by elapsed time instead, file
  reading included. Each phone run decodes ten frames; each Mac run 40.
- **Median, p95 and slowest** are over the ten runs of a configuration. "RTF at p95 time" is
  the factor of the run at the 95th percentile of CPU time (nearest rank, so with ten runs it is
  the slowest run). The gate's 4x applies to the slowest.
- **Allocations, Mac:** the test-only `CRealtimeProbe` (libmalloc's `malloc_logger` hook) counts
  every allocator call on the bench thread inside a window: one window around each
  `cyrinx_stream_rx_push`, one around each `process` and its drains. Its negative control (one
  `malloc` of 24 bytes in a window) is counted before every bench. Bytes are the sizes
  requested.
- **Allocations, phones:** the debug build of `cyrinx-audio` links the allocator wrapped
  (`-Wl,--wrap=malloc,calloc,realloc,free,posix_memalign`; `alloc_probe.c`). It counts calls made
  by code inside `libcyrinx_audio.so`, that is the C core and its JNI binding, per thread, and
  logs the counts when a stream context is destroyed. It does not see allocations by the JVM
  or other libraries. "Capture-thread allocations" are those on `cyrinx-rx-capture`, the thread
  that calls `rxPush`; "worker allocations per frame" are those on `cyrinx-rx-worker` divided by
  frames delivered.
- **Memory, Mac:** peak resident size (`getrusage`) and the physical footprint after each run
  and every 100 frames of the soak. Peak resident size includes the generated input, which for
  the soak is about 730 MiB of samples, held in two copies.
- **Memory, phones:** `VmRSS` and `VmHWM` of the app process read from `/proc` every second
  during the run, and the native heap row of `dumpsys meminfo` every five seconds.
- **Per-thread CPU, phones:** `/proc/<pid>/task/*/stat` sampled every second (10 ms ticks);
  a thread that exits between samples loses its last interval, so for the short runs the app's
  own worker CPU figure is the one to use. The soak runs long enough for the sampled split to
  be meaningful, and it is quoted there.
- **Render time:** Mac, the duration of each `cyrinx_stream_tx_render` call
  (`CLOCK_UPTIME_RAW`, 41.7 ns resolution). Phones, the time from the end of one write to the
  null sink to the start of the next, which is one pass of `TransmitStream`'s writer loop: the
  JNI render call plus the loop's bookkeeping, not counting the sink's pacing sleep. The sink
  paces writes at 20 times real time so the control thread keeps frames prepared. "Calls with
  signal" excludes buffers that were all silence (gaps, lead-in and tail).

## C3-09: streaming receiver throughput

The merge gate's wording: "1,000 continuously replayed frames produce no duplicate or missing
delivery, memory remains bounded, reacquisition meets the declared frame/time bound, and
streaming demodulation sustains at least 4x real time on both the qualified Mac and the Pixel
7a with retained CPU/allocation traces." Profiles: 3 and 9 (registered), 12 and 14 (desk
profiles, both with the clock-corrected receiver).

### Mac

| Profile | Channels | Runs | Median RTF | RTF at p95 time | Slowest RTF | Push allocator calls | Worker allocations / frame | Worker MiB allocated / frame | Context MiB | Peak resident MiB | Duplicate / missing / reordered |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 3 | 1 | 10 | 38.9x | 38.3x | 38.3x | 0 | 65 | 33.3 | 1.99 | 121 | 0 / 0 / 0 |
| 3 | 2 | 10 | 38.8x | 38.4x | 38.4x | 0 | 82 | 35.0 | 3.00 | 147 | 0 / 0 / 0 |
| 9 | 1 | 10 | 38.6x | 37.9x | 37.9x | 0 | 65 | 51.1 | 2.51 | 167 | 0 / 0 / 0 |
| 9 | 2 | 10 | 36.4x | 36.0x | 36.0x | 0 | 82 | 53.6 | 3.79 | 205 | 0 / 0 / 0 |
| 12 | 1 | 10 | 79.4x | 70.8x | 70.8x | 0 | 130 | 36.9 | 1.89 | 149 | 0 / 0 / 0 |
| 12 | 2 | 10 | 67.9x | 59.9x | 59.9x | 0 | 147 | 39.4 | 3.06 | 185 | 0 / 0 / 0 |
| 14 | 1 | 10 | 165.2x | 160.9x | 160.9x | 0 | 130 | 28.5 | 1.80 | 149 | 0 / 0 / 0 |
| 14 | 2 | 10 | 132.4x | 121.6x | 121.6x | 0 | 147 | 31.0 | 3.02 | 188 | 0 / 0 / 0 |

Mac soak, profile 12 mono: 1000 delivered of 1000, 1000 with every block valid, duplicates 0, missing 0, reordered 0; 3999 s of audio at 72.9x; push allocator calls 0; footprint every 100 frames (MiB): 2264, 2266, 2268, 1895, 1520, 1520, 1520, 1520, 1520, 1520.

The Time Profiler trace of profile 12 mono (`mac/rx-p12-1ch.trace`, 6,167 samples, summarized
by `gate-evidence-tables.py` through `xctrace export`) puts 98 percent of samples under
`cyrinx_stream_rx_process`, 88 percent under `cyrinx_batch_decode_v2`, and 57 percent in
`cyrinx_viterbi` alone; blind clock-offset correction is 11 percent and the KISS FFT about 13
percent. The earlier run's trace gives the same shares within 0.5 percent.

### Pixel 7a and Moto G (2026)

Sources of the phone tables:

- gatebench: report `check-a5fe7dc.json`, revision a5fe7dc, started 2026-12-01T06:03:20-0800
- soak: report `check-065e4e7-soak-render.json`, revision 065e4e7, started 2026-12-01T06:36:02-0800
- render: report `check-065e4e7-soak-render.json`, revision 065e4e7, started 2026-12-01T06:36:02-0800

- Pixel 7a `38291JEHN00306`: google/lynx/lynx:17/CP3A.261005.002.A1/16269273:user/release-keys, SoC Google GS201, arm64-v8a
- moto g - 2026 `ZT4226T9HB`: motorola/nevada_g_sysu/utah:16/W1WNS36.18-114-3-2-1-1-1/bb91ee-4dbad:user/release-keys, SoC Mediatek MT6835, arm64-v8a

| Phone | Profile | Channels | Runs with correct deliveries | Runs with allocation counts read | Median RTF | RTF at p95 time | Slowest RTF | Median wall RTF | Worker CPU s (median) | Process CPU s (median) | Capture-thread allocations | Worker allocations / frame | Peak VmHWM MiB | Native heap alloc MiB (max sample) | Thermal before -> after | Foreground load seen |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Pixel 7a | 3 | 1 | 10/10 | 10/10 | 26.6x | 25.7x | 25.7x | 23.3x | 1.28 | 2.04 | 0 | 65 | 229 | 20.8 | 0->0 | android.hardware.sensors-service.multihal, android.process.media, com.android.systemui, com.google.android.gms.unstable, com.google.android.googlequicksearchbox, com.google.android.verifier, system_server |
| Pixel 7a | 3 | 2 | 10/10 | 9/10 | 25.4x | 24.6x | 24.6x | 22.2x | 1.34 | 2.67 | 0 | 82 | 244 | 27.8 | 0->0 | android.hardware.sensors-service.multihal, com.android.angle, com.android.systemui, com.google.android.apps.restore, com.google.android.gm, system_server |
| Pixel 7a | 9 | 1 | 10/10 | 9/10 | 24.1x | 23.8x | 23.8x | 21.2x | 2.01 | 3.88 | 0 | 65 | 258 | 78.1 | 0->0 | [eh_comp_thread], android.hardware.sensors-service.multihal, com.android.systemui, system_server |
| Pixel 7a | 9 | 2 | 10/10 | 9/10 | 23.0x | 22.7x | 22.7x | 20.4x | 2.10 | 4.17 | 0 | 82 | 262 | 81.1 | 0->0 | [kworker/u16, android.hardware.sensors-service.multihal, com.android.systemui, com.android.vending, system_server |
| Pixel 7a | 12 | 1 | 10/10 | 8/10 | 35.0x | 34.3x | 34.3x | 29.4x | 1.23 | 3.16 | 0 | 151 | 262 | 29.8 | 0->0 | android.hardware.sensors-service.multihal, com.android.systemui, system_server |
| Pixel 7a | 12 | 2 | 10/10 | 8/10 | 28.8x | 28.1x | 28.1x | 24.8x | 1.49 | 3.20 | 0 | 169 | 262 | 49.7 | 0->0 | android.hardware.sensors-service.multihal, com.android.systemui, system_server |
| Pixel 7a | 14 | 1 | 10/10 | 9/10 | 80.9x | 74.8x | 74.8x | 56.2x | 0.56 | 1.85 | 0 | 130 | 262 | 27.3 | 0->0 | android.hardware.sensors-service.multihal, com.android.systemui, com.google.android.apps.messaging, com.google.android.partnersetup, system_server |
| Pixel 7a | 14 | 2 | 10/10 | 6/10 | 64.2x | 61.9x | 61.9x | 47.7x | 0.71 | 2.08 | 0 | 147 | 262 | 27.6 | 0->0 | [rcuop/2], android.hardware.sensors-service.multihal, com.android.chrome, com.android.systemui, system_server |
| moto g - 2026 | 3 | 1 | 10/10 | 9/10 | 17.1x | 15.4x | 15.4x | 15.4x | 1.98 | 2.96 | 0 | 65 | 225 | 59.2 | 0->0 | [kcompactd0], [kswapd0], com.android.vending, com.dweekly.cyrinx.chat.app, com.google.android.apps.wellbeing, com.motorola.launcher3, com.motorola.smartfeed, installd, system_server |
| moto g - 2026 | 3 | 2 | 10/10 | 8/10 | 16.0x | 15.8x | 15.8x | 14.5x | 2.12 | 4.44 | 0 | 82 | 239 | 64.3 | 0->0 | com.android.networkstack.process |
| moto g - 2026 | 9 | 1 | 10/10 | 7/10 | 15.8x | 15.5x | 15.5x | 14.3x | 3.05 | 6.36 | 0 | 65 | 259 | 85.4 | 0->0 | none |
| moto g - 2026 | 9 | 2 | 10/10 | 5/10 | 14.4x | 14.2x | 14.2x | 13.1x | 3.35 | 7.07 | 0 | 82 | 267 | 89.5 | 0->0 | none |
| moto g - 2026 | 12 | 1 | 10/10 | 6/10 | 18.5x | 18.3x | 18.3x | 16.5x | 2.33 | 5.67 | 0 | 151 | 267 | 46.0 | 0->0 | com.android.systemui |
| moto g - 2026 | 12 | 2 | 10/10 | 7/10 | 15.2x | 15.1x | 15.1x | 13.9x | 2.83 | 5.75 | 0 | 169 | 267 | 52.2 | 0->0 | surfaceflinger |
| moto g - 2026 | 14 | 1 | 10/10 | 9/10 | 37.4x | 36.9x | 36.9x | 30.7x | 1.22 | 3.50 | 0 | 130 | 267 | 27.4 | 0->0 | none |
| moto g - 2026 | 14 | 2 | 10/10 | 8/10 | 30.0x | 29.6x | 29.6x | 25.5x | 1.51 | 4.03 | 0 | 147 | 267 | 26.9 | 0->0 | com.android.networkstack.process |

Every run delivered every transmitted payload once and in order, with no gap event, and the
first run of each configuration matched the host's batch decode field by field. The column
"runs with allocation counts read" is short of ten because the first version of the host
script found the counter's log lines by position in the phone's 256 KiB log ring, which other
apps' logging rotated; the counts of those runs were not lost on the phone but were not read.
Commit `065e4e7` reads them by time instead, and the repeated soak and render runs use it. All
of these retained counts, matrix, soaks and renders, were read before `d9ee68c` added a row
count to the counter's closing line, so a report whose thread lines were lost but whose
closing line survived could not be told from a complete one. They are observed counts, not
verified ones; the short run at `d9ee68c` is the only one read under the stricter check.

The 1,000-frame soaks, profile 12 mono, one continuous file of 4,069 s of audio (frames 4,800
samples apart), from `check-065e4e7-soak-render.json`:

| Phone | Delivered | Duplicate / missing / reordered / gap | Frames with a lost block | Elapsed s | Worker RTF | VmRSS MiB, min to max | VmRSS, last third minus middle third | Native heap allocated MiB, sampled | Capture-thread allocations | Worker allocations per frame | CPU s: worker / capture / app main thread |
|---|---|---|---|---|---|---|---|---|---|---|---|
| Pixel 7a | 1000 of 1000 | 0 / 0 / 0 / 0 | 0 | 121 | 41.2x | 223 to 296 | -0.0 MiB | 34.1 to 69.8 | 0 | 130 (36.9 MiB) | 98.1 / 9.4 / 104.0 |
| Moto G (2026) | 1000 of 1000 | 0 / 0 / 0 / 0 | 0 | 202 | 23.0x | 162 to 190 | -0.1 MiB | 28.5 to 52.6 | 0 | 130 (36.9 MiB) | 176.9 / 19.0 / 161.3 |

The first soak on each phone (`check-a5fe7dc.json`) gave the same deliveries and 41.1x and
23.0x, with the last third 0.7 and 1.8 MiB below the middle third. The soak's 130 worker
allocations per frame equal the Mac's. The matrix's 151 and 169 for profile 12 differ with the
input, not with start-up: replaying the matrix's ten-frame mono input on the host, the
automated review counted 130 allocations in six frame decodes and 182 in four, and the same
again when the input was repeated in one context. The matrix input carries added noise
(`generated_case`, standard deviation 0.002); the soak's and the Mac bench's frames carry none.
Which decoder path the extra allocations come from was not traced.

On both phones the receiver's snapshot after the soak shows zero real-time violations, zero
overflow, zero abandoned frames, ingress high water 48,480 of 96,000 sample frames and an
event queue high water of 1.

In the soak the HIL app's main thread used about as much CPU as the decoding worker (see the
per-thread figures). The likely cause, not verified, is the activity redrawing a 250-line log
view for every log line (`MainActivity.appendLog`). It runs on another core and does not enter
the worker's CPU time, but it is load a real application would not carry.

### Verdict for C3-09

- **Throughput: met** on the Mac and the Pixel 7a for profiles 3, 9, 12 and 14, mono and
  stereo, with the slowest run at 36.0x and 22.7x against 4x. The Moto G, measured as extra
  evidence, is at 14.2x or more. CPU traces are retained: per-run thread CPU on every device,
  a Time Profiler trace on the Mac and sampled per-thread CPU on the phones.
- **1,000 frames: met** on all three devices for profile 12 mono: no duplicate, missing or
  reordered delivery and every block of every frame valid.
- **Real-time push path allocates nothing: met as far as the instruments see.** On the Mac, 0
  allocator calls of any origin inside every push of every run (`malloc_logger`). On the
  phones, 0 allocations and 0 frees made by the C core or its JNI binding on the capture
  thread, in the 127 matrix runs whose counts were read and in both soaks; the counter does
  not see the Java runtime, and the input was a file, not an `AudioRecord` callback.
- **Memory bounded: not met as the specification words it.** Memory stops growing: the soak's
  resident size in the last third of the run is within 2 MiB of the middle third on each phone in both soaks,
  and the Mac's footprint is flat from frame 500 to 1,000. But the gate specification also
  requires that "the worker may allocate only through the configured allocator" and that
  high-water memory stay within the declared context plus caller buffers. The batch decoder
  the worker calls allocates 65 to 169 times per frame through the system allocator, 28 to 54
  MiB per frame on the Mac, and frees it before returning. That memory is outside the declared
  1.8 to 3.8 MiB context. STREAM_RX.md already lists this as not done; these numbers size it.
  The largest single item is very likely the Viterbi decoder's traceback table, `n * 64` bytes
  for `n` coded bits (`cyrinx_bulk.c`), not measured separately.
- **Not covered here:** reacquisition (tested digitally by the receiver's suites), and the
  gate specification's release-build condition on Android (the APK was a debug build; see
  above). The 4.0x threshold is still the specification's "candidate for critique"; nobody has
  approved it.

C3-09 as a whole is therefore not recorded as passed by this evidence; its throughput item is.

## C3-10: render cost

The merge gate: "rendering sustains the same 4x real-time budget as C3-09 on the qualified Mac
and the Pixel 7a with CPU and allocation traces retained", and the specification's "retain
p95/max callback time below that buffer's deadline".

Buffer sizes. On the Mac, 256 and 512 frames (5.33 and 10.67 ms at 48 kHz). On the phones the
writer hands `AudioTrack` 480 frames per write (10 ms), the adapter's default, and that is the
deadline measured against. The adapter's route description was not read without starting
audio; the night's retained smoke runs (`~/dev/cyrinx-artifacts/garage/android-stream-smoke-up-*`)
record `AudioTrack` buffers of 15,392 frames on the Pixel 7a and 16,416 on the Moto G, in
float, 48 kHz, mono, with `write_frames` 480. The track's buffer is therefore about 32 writes
deep; the per-write figure is the stricter one.

| Profile | Buffer | Calls | Median ns | p95 ns | p99.9 ns | Max ns | Deadline ms | Max / deadline | Render allocator calls | Underrun samples | Messages |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 3 | 256 | 597375 | 42 | 167 | 459 | 33500 | 5.33 | 0.00628 | 0 | 0 | 1000 |
| 3 | 512 | 298688 | 42 | 208 | 500 | 9093583 | 10.67 | 0.85252 | 0 | 0 | 1000 |
| 12 | 256 | 764625 | 42 | 167 | 458 | 511250 | 5.33 | 0.09586 | 0 | 0 | 1000 |
| 12 | 512 | 382313 | 42 | 167 | 417 | 149667 | 10.67 | 0.01403 | 0 | 0 | 1000 |

Median times sit at the clock's resolution (41.7 ns). The worst call differs by run: in this
run one profile-3 call at 512 frames took 9.09 ms, 85 percent of its 10.67 ms deadline, and one
profile-12 call at 256 frames 0.51 ms; in the earlier run at `d246435` the worst of all four
configurations was 32.9 microseconds (0.6 percent). The p99.9 stayed under 0.5 microseconds in
both. The bench runs at default priority on a shared machine, so an isolated multi-millisecond
call is most likely the thread being descheduled, not render work; that was not traced. Preparing a frame, which runs on
the control side and is not part of render, took a median of 2.0 ms (profile 12) and 2.8 ms
(profile 3).

| Phone | Profile | Messages completed | Write frames | Deadline ms | Calls with signal | Median us | p95 us | p99.9 us | Max us, signal | Max us, all calls | Max / deadline, all calls | Writer allocator calls | Underrun samples | Writer CPU s | Thermal before -> after |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Pixel 7a | 12 | 1000 | 480 | 10.00 | 394200 | 4.3 | 9.9 | 99.2 | 2729.9 | 2729.9 | 0.2730 | 0 | 27840 | 55.91 | 0 -> 0 |
| moto g - 2026 | 12 | 1000 | 480 | 10.00 | 394200 | 6.1 | 11.7 | 76.5 | 23642.8 | 23642.8 | 2.3643 | 0 | 28320 | 37.58 | 0 -> 0 |

The one underrun episode on each phone is at the start, before the first frame was prepared;
it is silence substituted while the 20x-paced sink waited, not a render cost.

The table is the second run on each phone. All runs of 1,000 profile-12 messages, worst
writer pass of any buffer, silent or not: Pixel 7a 2.95 ms (run 1, `check-a5fe7dc.json`) and
2.73 ms (run 2); Moto G 3.78 ms (run 1), 23.64 ms (run 2) and 20.66 ms (run 3,
`android/repeat/check-065e4e7-render-moto.json`). The sink times a pass from the end of the
previous write, so the first write of each run (one of 472,886) is not timed; the maxima above
exclude it. The
p99.9 stayed under 0.13 ms in every run, so these are isolated passes. The sink records percentiles, not each pass, so how many passes
exceeded 10 ms is not known, nor whether the writer thread was descheduled, paused by the
runtime, or slowed by a frequency change. In run 1 the allocation counter's lines were not
read (the log-position fault described above); runs 2 and 3 read them.

### Verdict for C3-10

- **Render cost within the deadline, null sink: met** on the Mac (256 and 512 frames, profiles 3
  and 12, worst call 85 percent of its deadline in one run and 0.6 percent in the other; see the
  caution above) and on the Pixel 7a (480 frames, profile 12,
  worst writer pass 30 percent of its deadline, p95 under 0.3 percent), across 1,000 messages
  in each run. These are the two targets the gate names.
- **Moto G, extra evidence: not met per write.** Two of three runs had a writer pass of about
  twice the 10 ms write period, the worst 23.6 ms. Against the track's 16,416-frame buffer (342 ms), which is what
  a blocking `AudioTrack` writer must keep ahead of, the worst pass is 7 percent; the gate
  specification names a callback buffer, and for a blocking writer which of the two applies is
  a decision, not a measurement.
- **Render path allocates nothing: met as far as the instruments see** on the Mac (0 allocator
  calls of any origin in every render call) and on both phones (0 allocations and 0 frees by
  the C core or its binding on the writer thread in each run whose counts were read; the Java
  runtime is not counted).
- **Not met: a live callback measurement.** A null sink shows the work per buffer. It does not
  show what a live output does: an `AudioTrack` write blocks until there is room, the platform
  can preempt the writer, and the Mac's Core Audio callback runs on a real-time thread with its
  own deadline. What remains: per-write timing and `AudioTrack.underrunCount` over a
  1,000-message run to the speaker on the Pixel 7a (an acoustic run, which this workstream may
  not do); the same through the Apple adapter's Core Audio callback on the Mac; and an Apple
  mobile target. The specification also wants the buffer and timing thresholds fixed from
  target data before promotion; these numbers can serve, but nobody has fixed them.

## Air Link replay fixtures

The twelve `desk-air-*` cases in `Tests/Fixtures/conformance/november-batch.json` window one dense
control frame (slot 0) and one record frame (slot 1) per profile per phone out of the screen's
recordings, with the screen's own cutting rule (`score()` in `scratch/garage/scrambler_air_screen.py`
at `61a05da`: one alignment per capture, from 3,072 samples before the frame to 8,000 after it).
Each case names the phone's original recording by archive-relative path and SHA-256 and gives
the window's start, length and SHA-256, as the November cases do; the checkout holds no
recording. Provenance per case is in `Tests/Fixtures/conformance/desk-air-20261201.provenance.json`.
`Tests/BatchReplay/README.md` describes them.

| Case | Blocks | Receiver / reason | Window SHA-256 |
|---|---|---|---|
| p11 Pixel control | 21/21 | MRC / 1 | `ffee947a…` |
| p11 Pixel record | 21/21 | MRC / 1 | `3d687dee…` |
| p11 Moto control | 21/21 | primary / 6 | `b69a681b…` |
| p11 Moto record | 21/21 | primary / 6 | `ff209323…` |
| p12 Pixel control | 42/42 | MRC / 1 | `bb5b5df7…` |
| p12 Pixel record | 41/42 | MRC / 1 | `1f713452…` |
| p12 Moto control | 42/42 | primary / 6 | `a9cdbddd…` |
| p12 Moto record | 42/42 | primary / 6 | `93e23db2…` |
| p13 Pixel control | 32/32 | MRC / 1 | `41a3ccb7…` |
| p13 Pixel record | 32/32 | MRC / 1 | `f4a08a43…` |
| p13 Moto control | 32/32 | primary / 6 | `b0e92771…` |
| p13 Moto record | 32/32 | primary / 6 | `5b51aadc…` |

Full hashes are in the manifest. Pixel cases decode both microphones, Moto cases channel 0 (the
Moto G reports one microphone on both channels). Expected results are direct C's; every block C
reports valid was checked against the transmitted bytes. The one lost block, in the Pixel's
profile 12 record, is the loss the screen recorded.

Results: on the host every case gives the same exact fields in C, Swift and Kotlin/JNI with the
KISS and Accelerate FFT backends, and in the sanitized C build (largest metric difference
4.4e-16, tolerance 1e-9); under ART on both phones the same (largest 1.2e-15).
`check-batch-replay.py` with the archive passed 198 results on this branch;
`--digital-only` prints the 16 retained recordings it skips (the four November cases and these
twelve); with both phones the run passed 254 results.

**On `main`**, whose runner was reworked by PR #125 while this branch was parked, the twelve
`desk-air-*` cases carry the `origin` and `provenance` fields that runner requires, generated by
`scratch/garage/desk_air_replay_fixtures.py` from the same facts as
`desk-air-20261201.provenance.json`; the `.pcm` reader and the optional `channels` field are in
its fixture loader. The skip notice is printed only: the versioned report schema has no field for
it. With the archive, the replay on the merged head passed 462 results, with all twelve desk-air
cases identical across the C, Swift, Kotlin/JNI and Kotlin binding lanes on both FFT backends and
in the sanitized C build. Nothing was re-run on the phones.

## Other findings

- **The integration branch's full gate fails before the tests.** `./scripts/check.sh` stops at
  `check-api-inventory.sh` because the streaming receiver's and adapters' public symbols (411
  entries on this branch, 420 on `origin/integration/launch-push`) are recorded as
  `new_unclassified`. The steps before it (claims, format, lint, the inventory's own tests)
  passed, and `swift test` run alone passed. The classification belongs to the PRs that add
  those symbols.
- **The app's peak resident size rose early in the receiver matrix and then stopped.** Each
  phone ran 80 receiver runs in one app process. The Pixel 7a's `VmHWM` went from 216.9 to
  262.0 MiB and reached that value on run 39; the Moto G's from 222.4 to 267.3 MiB, reached on
  run 34. Neither rose over the remaining runs, and within each soak resident size was flat. The
  early rise has not been traced to native or Java memory.
- **The desk profiles decode faster than profiles 3 and 9** on every device (profile 14 mono at
  80.9x on the Pixel 7a, 162x on the Mac), although they use the more expensive
  clock-corrected receiver: they carry fewer, longer symbols per second of audio.

## Not done

- A live-output render measurement and a live-capture throughput measurement (both need audio).
- A release-build APK measurement.
- Approval of the 4.0x threshold and of the render buffer and timing thresholds.
- Routing the decoder's transient allocations through the receiver's configured allocator, or
  declaring them in its memory bound.
- The debug allocation counter reports when the C context is destroyed, before the JNI binding
  frees its handle and scratch buffer, so those frees land in the next report. Real-time-thread
  counts are unaffected; moving the report to the end of the JNI destroy calls would fix it.

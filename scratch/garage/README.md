# Garage research tooling

## In plain English

Two things. Working out what radio settings a cautious link between two
particular devices should use, derived from what each device can actually emit
and hear rather than from what kind of device it is. And measuring how long a
room keeps echoing — refusing to give a number when the recording cannot support
one, which turns out to matter more than the measurement itself.

Several scripts play sound, record or drive a phone, among them `selfcal.py`, `ladder.py`, `link_smoke.py`
and anything else that imports `harness`. Read a script before you run it.

## What is here

| File | What it is |
|---|---|
| `geometries.py` | Conservative link geometries, one per directed link, with the source of every constant |
| `acquire.py` | Swept-sine acquisition with a declared observation horizon, and hardware capture helpers |
| `delay_spread.py` | Schroeder delay spread by Lundeby truncation, with explicit validity states |
| `selfcal.py` | Runs ADR 0006's two local phases: self-calibration and environmental sampling |
| `ladder.py` | Over-the-air ladder of coherent settings (band, guard, modulation), scored like `linkprobe.py`, optionally after clock-offset correction chosen by pilot EVM, and with `--blind` also by the research receiver (each phone microphone and both combined). `--speakers` sends each downlink cell with named arrangements of the Mac's two speakers. `--loopback` runs the whole path with no hardware |
| `ladder_summary.py` | Aggregates ladder results by cell across repeats |
| `band_spread.py` | Delay spread and guard-window signal-to-echo ratio per frequency band, from retained `crosscal.py` captures |
| `genie_sinr.py` | Per-bin signal-to-interference of a retained ladder capture against its regenerated transmit waveform, after fitting the clock offset |
| `resample_replay.py` | Replays retained ladder captures through the C decoder after resampling by a clock offset |
| `slide_experiment.py` | Separates the between-symbol and within-symbol effects of a clock offset, in a patched copy of the Python reference receiver |
| `clock_offset.c`, `clock_offset.py`, `build_clock_dylib.sh` | Research entry points for the clock-offset estimate, the resampler and a clock-corrected decode, now thin wrappers over the codec's internal functions (the clock-corrected receiver), plus a process-wide switch that puts the coherent pilot fit into the codec's released entry points for replay. Not part of the public C surface |
| `desk_receiver.py`, `test_desk_receiver.py` | Calls the codec's internal demodulator with an explicit receiver and scrambler mode, so research replays of unregistered geometries reach the clock-corrected receiver the batch decoder uses |
| `desk_retained_replay.py`, `test_desk_retained_replay.py` | Replays the retained 2026-11-30 ladder captures of the desk profiles' cells through the promoted receiver, beside what the research decoder recorded that night. Retained-replay evidence; the test runs only with `CYRINX_RETAINED_REPLAY=1`, and then fails the research run if the archive is absent |
| `blind_replay.py` | Replays retained ladder captures through the research decoder with nothing hinted, in five columns: live, hinted, fit only, blind clock, both |
| `cold_start.py`, `cold_start_block.sh`, `cold_start_table.py` | One scored cold-start attempt of the live link between two bench devices (idle, then both ends started; pass when each side holds the other's exact bytes and its own receipt by a deadline), with continuous recordings at every microphone and a failure stage; the runner for one block of cells; and the scoreboard tables. Method and results: `docs/research/cold-start-matrix-2026-12-02.md` |
| `pair_matrix.py` | Per-pair measurements with every device recording: two-way ranging for each pair, then per transmitter a minute of idle, known frames of profiles 1, 2, 7 and 11 to 15 with fresh payloads (first frame after idle kept apart), and sweeps per output channel; `score` decodes each frame with the batch decoder per microphone and combined, and turns sweeps into impulse responses |
| `direct_path.py`, `test_direct_path.py` | First arrival against later echoes for each ordered pair the phones can hear, with timing probes, a two-way distance and a triangle check; `plan`, `record` and `score`. Method and results: `docs/research/direct-path-ranging-2026-12-23.md` |
| `rangefind.py` | Two-way acoustic ranging between the Mac and the phone with no shared clock; needs the phone app's play-and-record command |
| `speaker_matrix.py` | Measures the path from each Mac speaker to each phone microphone in one clock-corrected recording, checks itself, and summarises what phase alignment or two streams could gain |
| `retain.py` | Decides where captures are kept: `~/dev/cyrinx-artifacts/garage/` unless `--outdir` or `$CYRINX_GARAGE_ARTIFACTS` says otherwise, and never inside a linked git worktree, which is deleted with its ignored files when removed. Also points the harness's raw phone pulls at that directory |
| `scrambler_air_screen.py`, `scrambler_air_diagnose.py`, `test_scrambler_air_screen.py` | Over-the-air screen of one scrambled profile against its unscrambled parent, or of a desk profile alone, decoded by the C batch receiver with dense control frames; and the measurements that explain a run in which nothing decoded: each frame's level, the strongest late arrival, and the research receiver's result. The test scores digital stand-ins for a recording, so it needs no hardware |
| `desk_air_replay_fixtures.py` | Cuts the batch replay's `desk-air-*` cases from the retained 2026-12-01 over-the-air screen of desk profiles 11 to 13 with the screen's own rule, checks every valid block against the transmitted bytes, and writes or verifies the cases and their provenance record. Needs the local archive |
| `measure_c.py`, `test_measure_parity.py`, `retained_measure.py` | ctypes binding to the C measurement core (`Sources/CCyrinx/cyrinx_measure*.c`, built by `./scripts/test-research.sh` as `libcyrinxmeasure.dylib`), its parity tests against the Python references on generated inputs, and its retained-replay parity against the archive, a separate tier run by `./scripts/test-research.sh --retained` that fails if the archive is absent; run it as a script to print the per-recording table |
| `test_geometries.py`, `test_delay_spread.py` | Offline tests, including a byte-exact round trip through the C codec and a retained real capture |

## Where captures go

Raw captures cannot be regenerated, so they are kept outside every checkout, in
`~/dev/cyrinx-artifacts/garage/`. The captures from the first two sessions were
lost because they were written inside worktrees that were later removed.

The raw files pulled from the phone go to `raw-phone-pcm/` inside that directory
(`retain.stage_phone_pulls`), not to `scratch/hw20k/data/` in the checkout. Each
tool writes its `.npz` only after its last capture, so until then the raw file is
the only copy.

Nothing in this repo backs the directory up. After a session, mirror it to the
Linux server, which on 2026-11-10 was done with:

```sh
rsync -a ~/dev/cyrinx-artifacts/garage/ trogdor:cyrinx-artifacts/garage/
```

That is a second copy on the same network, not an off-site backup.

## Working practices from the 2026-11-10 sessions

Proposed by the agent that ran the sessions, except where marked; not yet
confirmed by the owner.

- **Question the rig's defaults before tuning the modem.** The two largest gains
  that day came from defaults nobody had examined: decoding from phone channel 0
  only, and the Mac playing one signal on both speakers.
- **Make no assumption about which microphone is better (owner, 2026-11-11).** It
  depends on how the phone is lying or held. Record all of them and decide from
  what each hears.
- **Settle arrangement questions by decoded blocks.** The path-matrix measurement
  suggested the two speakers interfere; only paired decode runs showed which
  arrangement wins.
- **State the power budget beside any capacity comparison.** A phase-alignment
  bound was first reported at about 35% and was 13% once every arrangement was
  given the same per-speaker budget.
- **Write summary sentences from the table.** "Every repeated setting" was wrong by
  one cell and had been copied into four files.
- **When the blind result is worse than the hinted one, find out why.** Blind clock
  correction first decoded 242 blocks against 373 hinted; the cause was the pilot
  timing fit, which was the larger finding.
- **Exercise a harness mode when it is added.** The phone app's play-and-record
  command had never been able to start.

## Running the tests

`./scripts/test-research.sh`, from the repository root, builds both libraries below from the checkout and runs this directory's tests and `scratch/hw20k`'s with none skipped. The commands that follow do the same by hand.

```sh
python3 -m venv .venv && .venv/bin/pip install numpy pytest
clang -std=c11 -O2 -dynamiclib -Dkiss_fft_scalar=double \
  -ISources/CCyrinx/include -ISources/CCyrinx/kissfft \
  Sources/CCyrinx/cyrinx_bulk.c Sources/CCyrinx/cyrinx_fft.c \
  Sources/CCyrinx/kissfft/kiss_fft.c Sources/CCyrinx/kissfft/kiss_fftr.c \
  -o scratch/hw20k/libcyrinxbulk.dylib -lm
.venv/bin/python3 -m pytest scratch/garage/ -q
```

The two C-codec tests skip if the dylib is absent; every other test runs without
it.

`test_clock_offset.py` needs the research dylib loaded as the codec, so that its
pilot-fit switch reaches the decoder, and skips otherwise:

```sh
scratch/garage/build_clock_dylib.sh
CYRINX_BULK_CODEC_PATH=$PWD/scratch/garage/libcyrinxclock.dylib \
  .venv/bin/python3 -m pytest scratch/garage/ -q
```

## Two decisions worth knowing about

**These are not registry profiles, and nothing here adds a registry row.** The C
bulk codec takes a `cyrinx_bulk_config` directly, so host-side research never
resolves a profile through `Sources/CCyrinx/cyrinx_profiles.c`. Adding a row
would mean touching C3-04 contract surface — the canonical JSON fixture, the C
table, identity expectations, and their tests — while the Kotlin/JNI registry
view is still an open C3-04 merge gate, which would land a row with no JVM
representation. A registry row is what a geometry earns *after* it wins a
comparison.

**Bands come from endpoint capability, not from a role.** There is no "uplink" or
"downlink" geometry. The occupied band is a property of the transmitting device's
speaker and the receiving device's microphone, so it is computed as the
intersection of the two, capped at 18 kHz when a phone is transmitting because
both tested phone speakers are phase-incoherent above that
(`docs/NEGATIVE_FINDINGS.md` entry 9).

Naming the two ends "uplink" and "downlink" would bake in a topology — laptop
strong, phone weak — that is wrong for a laptop pair, wrong for a phone pair, and
wrong in an unpredictable direction for a high-end phone talking to a low-end
one. The iPhone emits 600–11000 Hz and the Moto G emits 600–14000 Hz, so on that
pair the cheaper phone carries the *wider* band; a role would get it backwards.
C3-18's merge gate is that two symmetric peers converge on complementary roles
elected at runtime, and capability travels in the beacon's capability hash, so
this follows the contract the delivery plan already set.

An endpoint that has not been characterized resolves to `UNKNOWN_ENDPOINT`, the
narrowest band measured on any device here, so unknown degrades to conservative
rather than optimistic. C3-20b replaces the measured table with per-endpoint
self-characterization at association time.

## The guard budget

`geometries.PRACTICAL_GUARD_BUDGET_MS` is 16.0 ms, equal to the 768-sample
cyclic prefix, and it is the number the garage plan's stage 1G gate compares
measured late energy against. It is declared here, before any batch, so it cannot
be argued afterwards. It is a spending decision, not a physical limit: the
profile validator accepts any prefix up to the FFT size, and a position beyond
the budget is recorded as one where further guard and MCS tuning is not justified
by current evidence.

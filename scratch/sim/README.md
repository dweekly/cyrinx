# Synthetic channel tester

## In plain English

This plays the modem's own signal through made-up echoes on a computer and reports
what breaks it. The echoes can move, because a phone in a hand changes how far each
echo travels. There is no room here and no hardware. A failure is a reason to look
closer. A pass says nothing about whether the modem works in a real room.

What it found on 2026-12-24 is in
[docs/research/moving-echoes-2026-12-24.md](../../docs/research/moving-echoes-2026-12-24.md).

## Files

| File | What it is |
|---|---|
| `channel.py` | The channel: paths with a strength, polarity and changing delay, plus clock offset and white noise |
| `core.py`, `probe.c` | Builds the C core from this checkout, with the synchronizer's decisions logged and its early-arrival fraction adjustable |
| `attribute.py` | Says which stage lost a frame, by changing one thing and decoding again |
| `study.py`, `report.py` | The two studies, `timing` and `motion`, and their tables |
| `cases.json`, `test_cases.py` | The smallest known failures, and nearby conditions that must keep working |
| `test_sim.py` | Checks on the channel, and that the logged core decodes exactly as the shipped one |
| `results/` | The rows and tables behind the write-up |

## Running

From the repository root, with numpy, scipy and pytest in `.venv` and a C compiler:

```sh
.venv/bin/python -m pytest -q scratch/sim
.venv/bin/python scratch/sim/study.py motion /tmp/sim/motion.jsonl
.venv/bin/python scratch/sim/study.py timing /tmp/sim/timing.jsonl
.venv/bin/python scratch/sim/study.py report /tmp/sim
```

Each study took 10 to 15 minutes on four cores. An interrupted study resumes, and
refuses to continue a file that different code wrote. `scripts/test-research.sh`
runs the tests.

## When a test in `test_cases.py` fails

- **A known failure now decodes.** Good news: move the case to `survives` in
  `cases.json`, so that it stays fixed.
- **A surviving case broke.** The receiver got worse at something it could do.

## Limits

- White noise, one microphone, and two paths in the studies. Echo strength does not
  change as a path lengthens.
- No speaker or microphone response, clipping, distortion or phone audio processing.
- The channel has not been checked against a recording. No retained recording has a
  deliberately moving device.
- `core.py` edits a temporary copy of the C sources. If the synchronizer's text
  changes, the build stops and `core.INSTRUMENT` needs updating.

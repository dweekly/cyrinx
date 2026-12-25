# Research scripts

## In plain English

This is the workshop, not the product. It holds the Python programs that worked out how Cyrinx should
send data by sound, the experiments that did not work, and the tools that replay saved recordings. They
are kept so that results can be checked. Nothing here is supported or needed to use the library: for
that, start with [Examples/README.md](../Examples/README.md).

**Many of these scripts play loud sound, record from a microphone and change the volume of the Mac or
the phone.** Read a script before you run it. In `hw20k/` and `garage/`, assume that any script which
imports `harness` or `ios_harness` can do so. Commands and volume warnings are in
[docs/BENCH.md](../docs/BENCH.md).

## Where things are

| Folder | What it holds |
|---|---|
| [`hw20k/`](hw20k/NOTES.md) | The reference modem in Python (`modem.py`), which the C code was written to match, and the measurements between touching devices from June and July 2026. `mfsk.py` is the slow tone signal. `harness.py` drives an Android phone, `ios_harness.py` an iPhone. `NOTES.md` is the lab notebook |
| [`garage/`](garage/README.md) | Tools for devices apart on a desk, from September 2026 on: echo and range measurement, the timed attempts to exchange a first message, and replays of saved recordings |
| [`message_times/`](message_times/README.md) | Times one message between two simulated devices, without echo or noise |
| [`sim/`](sim/README.md) | A simulator: plays the modem's signal through made-up echoes and rooms, or a room that was measured, and reports what breaks it. A simulated pass is not evidence about a real room |
| [`moving/`](moving/README.md) | A trial receiver that keeps following the echoes while a device moves. Tested in simulation only; the library does not use it |
| `spikes/` | Small experiments, each run to answer one question: [which slow signal devices should use to find each other](spikes/bootstrap_bearer_c3_11/README.md), [a shorter control message](spikes/control_frame_c2/README.md), [a variant of the fast signal](spikes/dfts_ofdm_8c/README.md), and the first try at simulated rooms (`sim_feasibility/`) |
| [`rank11a_mimo/`](rank11a_mimo/README.md) | A check of whether saved recordings could show two independent sound paths at once. They could not |
| [`decoder_bench/`](decoder_bench/README.md) | Compares two versions of the decoder for differences and speed |
| [`fft/`](fft/README.md) | Checks that different Fourier transform libraries agree |

The loose scripts in this folder are separate one-off trials of ideas, such as sending
data by vibration, secure pairing, and avoiding background tones. Most are calculations on made-up
signals, so the figures they print describe the script's assumptions, not a device or a room.

What was learned, including what failed, is in [docs/RESULTS.md](../docs/RESULTS.md) and
[docs/NEGATIVE_FINDINGS.md](../docs/NEGATIVE_FINDINGS.md). Terms are in the
[glossary](../docs/GLOSSARY.md).

## Running the tests

On a Mac, `./scripts/test-research.sh` builds the C code and runs the tests in `hw20k/`, `garage/`, `moving/`,
`sim/` and two of the `spikes/`. They play no sound. The scripts need NumPy and SciPy, and those that use sound also need `sounddevice`, in the
project's own environment:

```sh
python3 -m venv .venv
.venv/bin/pip install numpy scipy sounddevice pytest
```

Recordings are too large to keep here, so some replay tools need files that are not in this repository.

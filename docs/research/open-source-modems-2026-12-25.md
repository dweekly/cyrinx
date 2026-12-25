# Cyrinx beside other open source sound modems, 2026-12-25

**Every number here is SIMULATED.** No sound was played. The programs and the compression are real, the rooms
are made up, and the comparison was made by Cyrinx's own developers. It says how these programs did in this
test, not which is best in a real room.

## In plain English

Five other packages sent messages through the same 24 simulated rooms as Cyrinx: ggwave, aicodix/modem, Quiet,
minimodem and amodem.

- **About 16 bytes:** Cyrinx and ggwave read every message. Cyrinx needs 0.64 s of sound, ggwave 1.83 or 2.41 s.
- **About 140 bytes:** Cyrinx read all 24 in 1.15 s. aicodix sent 128 bytes in 1.09 s and read 22.
  ggwave read 23 and needs 9.26 s.
- **About 5,000 bytes:** Cyrinx profile 11 read 22 of 24 in 3.97 s. No other package got more than 4 through.
  aicodix's setting of this size takes 4.10 s and read none; its sturdier 1,024-byte setting read 11.
- **Heavy compression is where Cyrinx loses.** After Opus at 16 kbit/s, ggwave read 19 or 20 of 24, aicodix 11
  at its sturdiest, and Cyrinx none. After MP3 at 64, Cyrinx's large messages all failed too, while aicodix still
  read 11 at 1,024 bytes.
- **Garbled output:** minimodem has no checksum, so it prints whatever it hears, often beside a whole message.
  The others gave out nothing here that was not sent, though ggwave did three times in the longer
  [compression study](audio-compression-2026-12-25.md).

## Results, 24 rooms

Messages read whole. In brackets, tries in which the program gave out
something that was not sent, which includes stray characters beside a whole message. Correct but incomplete output
is not counted there. Differences of
one to three rooms mean nothing.

| Signal | Bytes | Sound | No compression | Noise matched to its band | MP3 64 | Opus 16v | Opus 64 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Cyrinx short control | 16 | 0.64 s | 24 | 24 | 24 | 0 | 24 |
| Cyrinx short control | 140 | 1.15 s | 24 | 24 | 24 | 0 | 24 |
| Cyrinx short control | 248 | 1.15 s | 24 | 24 | 22 | 0 | 23 |
| Cyrinx profile 17 | 768 | 1.41 s | 22 | 23 | 0 | 0 | 6 |
| Cyrinx profile 14 | 2,816 | 4.22 s | 24 | 23 | 0 | 0 | 2 |
| Cyrinx profile 11 | 5,376 | 3.97 s | 22 | 22 | 0 | 0 | 0 |
| Cyrinx profile 16 | 12,032 | 4.48 s | 12 | 15 | 0 | 0 | 0 |
| ggwave normal | 16 | 2.41 s | 24 | 24 | 24 | 19 | 24 |
| ggwave fast | 16 | 1.83 s | 24 | 24 | 24 | 19 | 24 |
| ggwave fast | 140 | 9.26 s | 23 | 24 | 24 | 20 | 24 |
| aicodix QPSK 1/2 short | 128 | 1.09 s | 22 | 21 | 22 | 11 | 20 |
| aicodix QPSK 2/3 short | 171 | 1.09 s | 16 | 18 | 16 | 1 | 16 |
| aicodix QAM16 1/2 normal | 1,024 | 2.73 s | 11 | 14 | 11 | 0 | 11 |
| aicodix QAM64 1/2 normal | 2,048 | 3.55 s | 9 | 9 | 7 | 0 | 6 |
| aicodix QAM1024 2/3 normal | 5,472 | 4.10 s | 0 | 0 | 0 | 0 | 0 |
| Quiet `audible` | 16 | 0.24 s | 13 | 14 | 10 | 0 | 12 |
| Quiet `audible` | 140 | 1.72 s | 9 | 8 | 4 | 0 | 8 |
| Quiet `audible-7k-channel-0` | 16 | 0.10 s | 8 | 6 | 0 | 0 | 1 |
| Quiet `audible-7k-channel-0` | 140 | 0.22 s | 5 | 4 | 0 | 0 | 0 |
| Quiet `audible-7k-channel-0` | 5,000 | 5.88 s | 3 | 3 | 0 | 0 | 0 |
| minimodem 300 | 16 | 0.55 s | 6 (11) | 3 (14) | 6 (8) | 4 (14) | 6 (10) |
| minimodem 300 | 140 | 4.68 s | 4 (12) | 2 (18) | 4 (14) | 0 (19) | 4 (14) |
| minimodem 300, `-c 0.5` | 16 | 0.55 s | 5 (24) | 6 (24) | 6 (24) | 6 (24) | 6 (24) |
| minimodem 300, `-c 0.5` | 140 | 4.68 s | 7 (24) | 3 (24) | 7 (24) | 2 (24) | 4 (24) |
| minimodem 1200 | 16 | 0.14 s | 8 (24) | 8 (24) | 7 (23) | 0 (23) | 9 (22) |
| minimodem 1200 | 140 | 1.17 s | 6 (24) | 3 (24) | 5 (23) | 0 (24) | 8 (22) |
| minimodem 1200 | 5,000 | 41.67 s | 4 (24) | 3 (24) | 2 (24) | 0 (24) | 1 (24) |
| amodem 1 kbit/s | 16 | 0.76 s | 4 | 5 | 1 | 0 | 2 |
| amodem 1 kbit/s | 140 | 1.75 s | 3 | 5 | 1 | 0 | 2 |
| amodem 1 kbit/s | 5,000 | 41.39 s | 3 | 3 | 1 | 0 | 2 |

All of them read all three clean messages without compression.

## Where the comparison is uneven

- **The rooms come from Cyrinx's simulator.** Rooms 300 to 323 were not used for tuning, but Cyrinx's developers
  chose what the rooms are like, and work on Cyrinx has used others of the same kind.
- **Width.** Cyrinx's large profiles spread over about 0.5 to 17 or 23 kHz. aicodix keeps to 2.4 kHz, so
  it fits narrow channels where Cyrinx's do not. Carrying 5 kB in 4 s through a tenth of the width is much
  harder, so its result there is no surprise.
- **Noise.** In the main columns each signal arrives equally strong in the same noise, set between 2 and 20 kHz.
  Most of these noises are stronger below 2 kHz, where aicodix, minimodem and amodem play. "Noise matched to its
  band" repeats the test with the same signal to noise ratio inside the band that holds 98% of each signal's
  power, both measured while the signal sounds. The picture is the same.
- **Not the compression study's levels.** That study sets noise by the signal's power between 2 and 20 kHz, this
  one by its whole power, so a few of the same signals and rooms come out differently.
- **Settings.** Each package ran as it comes, with the settings named. Quiet and minimodem can be tuned, and only
  one change was tried, a lower threshold for minimodem (`-c 0.5`). Other profiles may do better.
- **One message, one try.** No resending, no movement, one microphone, 0.23 to 2.8 m.
- **The likely reason** the others fail is echo, since all read the clean sound. That was not tested.

## Versions

| Package | Version | Where from |
|---|---|---|
| Cyrinx | commit `c478682` | this repository |
| [ggwave](https://github.com/ggerganov/ggwave) | 0.4.3 | Python package |
| [aicodix/modem](https://github.com/aicodix/modem) | commit `8fb4ea7` | built from source |
| [Quiet](https://github.com/quiet/quiet) | commit `b64a058` | built from source with its `liquid-dsp` and `libfec` |
| [minimodem](http://www.whence.com/minimodem) | 0.24 | Ubuntu package |
| [amodem](https://github.com/romanz/amodem) | 1.16.0 | Python package, with numpy older than 2.3 |

ggwave's 140 bytes is the most its Python call takes. aicodix sends fixed sizes, so its nearest ones were used.

## Repeat it

```sh
AICODIX=folder QUIET=folder AMODEM=path .venv/bin/python scratch/sim/packages.py run /tmp/packages.jsonl
.venv/bin/python scratch/sim/packages.py report /tmp/packages.jsonl
```

[`packages.py`](../../scratch/sim/packages.py) skips a package it can't find and says so. The rows are in
`scratch/sim/results/packages.jsonl.gz`. The whole run takes about 20 minutes on four cores. The compression
settings are explained in the [compression study](audio-compression-2026-12-25.md).

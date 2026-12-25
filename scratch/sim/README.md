# Channel simulator

## In plain English

This plays the modem's own signal through echoes and noise on a computer and reports
what breaks it. It has four levels:

- **One moving echo**, to find out why something fails.
- **Random rooms**, with many echoes, several kinds of noise and a microphone that can move.
- **Replay** of a room that was measured, compared with what really decoded there.
- **Conversations** between two copies of the real link code in those random rooms, timed from pressing send
  to confirmed.

No sound is played. A failure is a reason to look closer. A pass is not evidence that the
modem works in a real room.

What it found on 2026-12-24 is in the write-ups on
[moving echoes](../../docs/research/moving-echoes-2026-12-24.md), on
[random rooms and the replay](../../docs/research/simulated-rooms-2026-12-24.md) and on
[whole conversations](../../docs/research/simulated-conversations-2026-12-24.md).

## Files

| File | What it is |
|---|---|
| `channel.py` | The channel: paths with a strength, polarity and changing delay, plus clock offset and white noise |
| `core.py`, `probe.c` | Builds the C core from this checkout, with the synchronizer's decisions logged and its early-arrival fraction adjustable |
| `attribute.py` | Says which stage lost a frame, by changing one thing and decoding again |
| `step_change.py` | Moves one echo once, at different times in the frame |
| `rooms.py` | A random box-shaped room, five kinds of noise, and a microphone that is still or moves |
| `replay.py` | Replays a `pair_matrix.py` recording's channel, noise and clock, and scores the prediction |
| `study.py`, `report.py` | The studies, `timing`, `motion`, `rooms`, `devices`, `mics`, `held`, `speaker` and `length`, and their tables |
| `conversation.py` | Two phones holding a conversation in a random room, and its tables |
| `garage_talks.py` | The garage trial of 2026-12-25 held again, beside the real times ([results](../../docs/research/simulated-garage-2026-12-25.md)) |
| `distance_study.py` | Two phones in three ordinary rooms, 0.5 to 3 m apart, with more or less noise ([results](../../docs/research/simulated-distances-2026-12-25.md)) |
| `phones.json` | Measured strength at each pitch between a Pixel 7a and a Moto G, and to their own microphones |
| `compare.py` | Decodes the same simulated sound with two versions of the receiver, with and without a loud burst |
| `codec_study.py` | Compresses each signal as MP3, AAC or Opus, clean or after a room, and decodes it; compares ggwave. Needs ffmpeg ([results](../../docs/research/audio-compression-2026-12-25.md)) |
| `packages.py` | Sends messages with aicodix/modem, Quiet, minimodem, amodem, ggwave and Cyrinx through the same rooms ([results](../../docs/research/open-source-modems-2026-12-25.md)) |
| `cases.json`, `test_cases.py` | Small known failures, and nearby conditions that must keep working |
| `test_sim.py` | Checks on the channel, and that the logged core decodes exactly as the shipped one |
| `test_trouble.py` | Messages still arrive, once, after steps of the live link failed for a while or one phone was interrupted |
| `test_second_microphone.py` | Running out of memory while two microphones are decoded is a failure, not an empty frame |
| `test_rooms.py`, `test_replay.py`, `test_compare.py`, `test_conversation.py`, `test_garage_talks.py`, `test_distance_study.py` | Checks on the rooms, on the replay with a made-up recording, on the comparison and on the conversations |
| `results/` | The rows and tables behind the write-up |

## Running

From the repository root, with numpy, scipy and pytest in `.venv` and a C compiler:

```sh
.venv/bin/python -m pytest -q scratch/sim
.venv/bin/python scratch/sim/study.py motion /tmp/sim/motion.jsonl
.venv/bin/python scratch/sim/study.py timing /tmp/sim/timing.jsonl
.venv/bin/python scratch/sim/study.py rooms /tmp/sim/rooms.jsonl
.venv/bin/python scratch/sim/study.py devices /tmp/sim/devices.jsonl
.venv/bin/python scratch/sim/study.py mics /tmp/sim/mics.jsonl
.venv/bin/python scratch/sim/study.py held /tmp/sim/held.jsonl
.venv/bin/python scratch/sim/study.py speaker /tmp/sim/speaker.jsonl
.venv/bin/python scratch/sim/study.py length /tmp/sim/length.jsonl
.venv/bin/python scratch/sim/study.py report /tmp/sim
.venv/bin/python scratch/sim/step_change.py
.venv/bin/python scratch/sim/compare.py origin/main   # this checkout against main
.venv/bin/python scratch/sim/conversation.py run /tmp/sim/conversation.jsonl --rooms 0 4   # add --commit HASH
.venv/bin/python scratch/sim/replay.py check RECORDING_FOLDER /tmp/sim/replay.jsonl
```

`conversation.py` manages about 6 conversations a minute on four cores, so 40 rooms, held or moved six ways, take
about 40 minutes. Use it for a change to the link or the session engine.

`speed_check.py run FOLDER` plays 24 such conversations in about three minutes and fails if messages take
clearly longer than the times in `speed_check.json`, or get lost. `.github/workflows/message-speed.yml` runs it
after merges that change the C core; when several come quickly, only the newest of the waiting ones. A held phone
may still lose some of its longer messages. When a change is meant to alter the times, store the new ones with
`speed_check.py store FOLDER` in the same pull request.

Use `compare.py` for a change to the receiver. It uses rooms the studies do not report on; pass `--rooms`
to choose others for a final check, so that a change is not judged on rooms it was tuned on.

`motion` and `timing` each took 10 to 15 minutes on four cores, and `rooms` about 25. The
recordings for `replay.py` are kept outside the repository. An interrupted study resumes, and
refuses to continue a file that different code wrote. `scripts/test-research.sh`
runs the tests.

## When a test in `test_cases.py` fails

- **A known failure now decodes.** Good news: move the case to `survives` in
  `cases.json`, so that it stays fixed.
- **A surviving case broke.** The receiver got worse at something it could do.

## Limits

- `timing` and `motion` use white noise, one microphone and two paths, and echo strength
  does not change as a path lengthens.
- `rooms` has one microphone, the same echo decay at every frequency, and no speaker or
  microphone response. `devices` adds a measured one, for one Mac and one Pixel. `mics`
  adds a second microphone as good as the first, with separate noise. `speaker` adds error made by the speaker, and `length` cuts the frames short. Late echoes keep their strength as the microphone moves. It has not
  been checked against a real room.
- `replay` covers one session with still devices, and predicts whether a frame works much
  better than how many of its blocks arrive.
- Nothing here models clipping, distortion that depends on loudness, or phone audio processing, and no retained
  recording has a deliberately moving device.
- `core.py` edits a temporary copy of the C sources. If the synchronizer's text
  changes, the build stops and `core.INSTRUMENT` needs updating.

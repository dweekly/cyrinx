# Do the signals survive MP3, AAC and Opus? 2026-12-25

**Every number here is SIMULATED.** No sound was played. The compression is real (ffmpeg), the rooms are
made up. A pass is not evidence that the modem works in a real room.

## In plain English

Could a phone play a short burst that leaves a label inside someone else's recording, to be read later from
an MP3 or a voice memo? That needs a signal that survives audio compression.

- **The short control sound survives ordinary compression.** At 64 kbit/s and up it carried 16, 64 or
  140 bytes in about one second through MP3, AAC and Opus, in nearly every one of 24 simulated rooms.
  Its 248-byte size needs a little more: it mostly failed with AAC at 64.
- **It does not survive the lowest bit rates.** At 32 kbit/s with Opus, 16 bytes arrived in all 24 rooms, 64 bytes in 15
  and 140 bytes in 11; with AAC, 16 bytes in 10 and the others in none. At 16 kbit/s, a setting meant for speech, nothing arrived in any room.
- **ggwave is sturdier there and far slower.** It got most messages through even at 16 kbit/s. For 140 bytes
  it needs 9.3 s of sound where the control sound needs 1.15 s.
- **Bulk frames need a high-quality recording to be dependable.** Profiles 14 and 17 mostly survived MP3 at 128
  kbit/s. At 96 they passed in 16 to 20 of 24 rooms, at Opus 64 in 3 and 7, and at MP3 64 in none. The touching-distance
  profiles 1 to 5 failed at every setting in two clean tries each; they were not tried in a room.

So a label in a recording is realistic with a signal that already exists, if the recording is kept at
64 kbit/s or better. Two or three kilobytes are dependable only at MP3 128 or
better: profile 14 got through 23 of 24 rooms there, and 16 or 17 at 96.

## What was done

[`scratch/sim/audio_compression.py`](../../scratch/sim/audio_compression.py) encodes a message, optionally sends it through a room,
compresses and decompresses it, and decodes it with the C core at commit `e2ef5cd`. All audio is mono at
48 kHz. "Clean" is the bare signal with half a second of silence each side. The rooms are numbers 300 to 323
of the [simulated rooms](simulated-rooms-2026-12-24.md), not used for tuning anything: one still microphone,
0.23 to 2.8 m away, signal to noise 10 to 40 dB, echo lasting 0.16 to 0.78 s. The signals in the tables below met
all 24 rooms. Profiles 1 to 5, 13 and 15 were only tried clean, and 6 to 10 not at all. Bit rates are what ffmpeg was asked for; what it used can differ, most for AAC at 64, which averaged
90 on the clean bulk frames and 67 in rooms.

MP3 is LAME, Opus is libopus (`v` marks its speech mode), and AAC is ffmpeg's own encoder, which is not the
one in phones. ggwave 0.4.3 ran through its Python package with its audible protocols.

## Small messages, 24 rooms

Messages read whole. Before compression all were read in every room, except ggwave fastest (22) and ggwave
64 bytes (23).

| Signal | Bytes | Sound | MP3 64 | MP3 128 | AAC 32 | AAC 64 | AAC 128 | Opus 16v | Opus 24v | Opus 32 | Opus 64 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Short control sound | 16 | 0.64 s | 24 | 24 | 10 | 24 | 24 | 0 | 15 | 24 | 24 |
| Short control sound | 64 | 0.81 s | 24 | 24 | 0 | 23 | 24 | 0 | 0 | 15 | 24 |
| Short control sound | 140 | 1.15 s | 24 | 24 | 0 | 23 | 24 | 0 | 0 | 11 | 24 |
| Short control sound | 248 | 1.15 s | 22 | 24 | 0 | 6 | 24 | 0 | 0 | 0 | 23 |
| Older tone signal, 120 ms | 16 | 1.13 s | 24 | 24 | 0 | 24 | 24 | 0 | 4 | 11 | 24 |
| Older tone signal, 240 ms | 16 | 2.09 s | 24 | 24 | 0 | 24 | 24 | 0 | 15 | 19 | 24 |
| ggwave normal | 16 | 2.41 s | 24 | 24 | 23 | 24 | 24 | 19 | 24 | 24 | 23 |
| ggwave fast | 16 | 1.83 s | 24 | 24 | 23 | 24 | 24 | 20 | 24 | 24 | 24 |
| ggwave fastest | 16 | 1.26 s | 22 | 22 | 20 | 22 | 21 | 18 | 21 | 21 | 23 |
| ggwave fast | 64 | 4.65 s | 24 | 24 | 24 | 24 | 24 | 18 | 24 | 24 | 24 |

ggwave fast with 140 bytes, the most its Python call takes, was tried in 8 of the rooms: 8 of 8 without
compression and at MP3 64, 7 of 8 at AAC 64, 5 of 8 at Opus 16v. The larger sizes were cut short because
the machine stopped.

ggwave returned three wrong messages as if they were right, out of 1,352 tries in rooms. No Cyrinx signal
returned a wrong one; each checks a 32-bit checksum.

## Bulk frames, 24 rooms

Frames read whole, with the share of 256-byte blocks in brackets. All failed at MP3 64, AAC 32 and Opus 32
and below.

| Profile | Bytes | No compression | MP3 96 | MP3 128 | MP3 192 | AAC 64 | AAC 128 | Opus 64 | Opus 96 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 11 | 5,376 | 23 (99%) | 6 (40%) | 15 (83%) | 19 (93%) | 0 (0%) | 13 (67%) | 0 (0%) | 1 (35%) |
| 12 | 10,752 | 19 (86%) | 0 (0%) | 0 (27%) | 11 (67%) | 0 (0%) | 3 (22%) | 0 (0%) | 0 (0%) |
| 14 | 2,816 | 24 (100%) | 17 (89%) | 23 (99.6%) | 23 (99.6%) | 0 (2%) | 19 (88%) | 3 (29%) | 16 (88%) |
| 16 | 12,032 | 12 (71%) | 0 (0%) | 6 (44%) | 12 (68%) | 0 (0%) | 1 (24%) | 0 (0%) | 0 (0%) |
| 17 | 768 | 22 (97%) | 20 (89%) | 23 (97%) | 23 (99%) | 0 (0%) | 18 (81%) | 7 (39%) | 19 (81%) |
| 18 | 3,072 | 14 (70%) | 0 (0%) | 7 (41%) | 13 (63%) | 0 (0%) | 1 (19%) | 0 (0%) | 0 (0%) |

Clean, five frames each, profiles 11 to 18 were all read whole at MP3 192 and AAC 128. Noise and echo make
compression harder: the encoder spends bits on them too, so a profile that passes clean at a setting can fail
in a room. That is the likely reason, not a tested one.

## What this does not show

- Speech or music over the burst. A label during a performance competes for bits.
- Phone recorders: their microphone processing, automatic volume and hardware encoders.
- Phone calls, which use other codecs and a narrower band.
- Re-compression, such as a recording uploaded to a site that encodes it again.
- Recorders further than 3 m away, or moving.
- Rates between the settings tried. Differences of one or two rooms out of 24 mean nothing.

## Repeat it

```sh
.venv/bin/pip install ggwave   # optional
.venv/bin/python scratch/sim/audio_compression.py run /tmp/codecs.jsonl --payloads 5 --rooms 24
.venv/bin/python scratch/sim/audio_compression.py report /tmp/codecs.jsonl
```

The rows are in `scratch/sim/results/codecs.jsonl.gz`. All signals together take about half an hour on four
cores; `--signals c16,p14` picks some.

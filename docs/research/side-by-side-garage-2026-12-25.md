# Cyrinx, ggwave and aicodix in real sound, 2026-12-25

## In plain English

A phone played the same kinds of short messages with three open source sound modems, equally loud, and another
phone recorded them. **This is real sound, but one garage, one placement and two phones lying still.** It was
made by Cyrinx's own developers.

- **Short messages played alone: all three work.** Cyrinx read every 16- and 140-byte message at every loudness, in
  both directions. ggwave missed a few, only at the loudest setting. For 140 bytes it needs 9.26 s of sound, against
  1.15 s for Cyrinx. aicodix/modem needs about as long as Cyrinx, 1.09 s for 128 bytes, and read all of them at the
  main microphone, and half at the Pixel's second one.
- **Under speech or music, Cyrinx's 16-byte sound held up best.** With the message about 10 dB below the programme, it
  was read in 16 of 16 tries at the main microphone, ggwave in 3, and aicodix's longer message in 3.
- **Bigger messages depend on the phone that plays.** Cyrinx's 2,816 bytes failed only at the quietest setting from
  the Moto. Its 5,376 bytes arrived whole in 14 of 32 tries, and 5 of the 18 failures lacked just one of 21
  blocks; the other failures were nearly all at the quieter settings.
  aicodix's 1,024 bytes were read every time from the Pixel and never from the Moto, and its 5,472 bytes never.
- **Compression decides the order.** The same recordings were then compressed and read again. Cyrinx's short messages,
  played alone, all survived MP3, AAC and Opus at 64 kbit/s. Below that ggwave does better, and at Opus 16 Cyrinx
  read nothing. Cyrinx's bigger messages survived MP3 at 128 at best.
- **Nothing wrong was given out** by any of them.

**What it does not show:** other rooms, distances or phones, movement, or a phone's own voice memo app, which also
processes the sound.

## Messages by themselves

Messages read whole. Each cell gives the four loudness settings in turn: the loudest, then 12, 24 and 36 dB below it.
The Pixel has two microphones and each was scored alone. The Moto's app recorded only one.

| Signal | Bytes | Sound | Sent, each setting | Pixel plays, Moto hears | Moto plays, Pixel hears, microphone 0 | The same, microphone 1 |
|---|---:|---:|---:|---|---|---|
| Cyrinx short control | 16 | 0.64 s | 4 | 4, 4, 4, 4 | 4, 4, 4, 4 | 4, 4, 4, 4 |
| ggwave fast | 16 | 1.83 s | 4 | 4, 4, 4, 4 | 0, 4, 4, 4 | 4, 4, 4, 4 |
| ggwave normal | 16 | 2.41 s | 2 | 2, 2, 2, 2 | 2, 2, 2, 2 | 2, 2, 2, 2 |
| Cyrinx short control | 140 | 1.15 s | 4 | 4, 4, 4, 4 | 4, 4, 4, 4 | 4, 4, 4, 4 |
| ggwave fast | 140 | 9.26 s | 4 | 3, 4, 4, 4 | 3, 4, 4, 4 | 4, 4, 4, 4 |
| aicodix QPSK 1/2 short | 128 | 1.09 s | 4 | 4, 4, 4, 4 | 4, 4, 4, 4 | 2, 2, 3, 1 |
| Cyrinx profile 17 | 768 | 1.41 s | 2 | 2, 2, 2, 2 | 2, 2, 1, 0 | 2, 2, 2, 0 |
| aicodix QAM16 1/2 normal | 1,024 | 2.73 s | 4 | 4, 4, 4, 4 | 0, 0, 0, 0 | 0, 0, 0, 0 |
| Cyrinx profile 14 | 2,816 | 4.22 s | 4 | 4, 4, 4, 4 | 4, 4, 4, 0 | 4, 4, 4, 0 |
| Cyrinx profile 11 | 5,376 | 3.97 s | 4 | 3, 2, 2, 0 | 4, 3, 0, 0 | 3, 2, 0, 0 |
| aicodix QAM1024 2/3 normal | 5,472 | 4.10 s | 2 | 0, 0, 0, 0 | 0, 0, 0, 0 | 0, 0, 0, 0 |

aicodix's QAM1024 was read 16 of 16 times from the played sound files themselves, so its build works.

In blocks of 256 bytes, of 84 sent at each setting, profile 11 delivered 83, 82, 79 and 0 from the Pixel, and 84, 83, 3 and
0 from the Moto at microphone 0. An app that can ask for missing blocks again would lose little at the louder settings.

## Messages under speech or music

The message was mixed into the programme and both came from the same phone. The programme's level was set once for each
14 s piece, and each modem always played at the same two points in it, so one may have met louder or quieter passages
than another. Take the ratios as nominal. Each cell gives the messages read
whole, of 8, with the message as loud as the programme, then 10 and 20 dB below it. Speech and music are added
together, 4 tries each.

| Signal | Bytes | Pixel plays | Moto plays, microphone 0 | Moto plays, microphone 1 |
|---|---:|---|---|---|
| Cyrinx short control | 16 | 8, 8, 6 | 8, 8, 7 | 8, 8, 7 |
| ggwave fast | 16 | 8, 3, 0 | 7, 0, 1 | 8, 4, 3 |
| Cyrinx short control | 140 | 8, 7, 2 | 8, 8, 5 | 8, 7, 2 |
| aicodix QPSK 1/2 short | 128 | 6, 2, 0 | 4, 1, 0 | 0, 0, 0 |

Speech was easier than music for most. The split is in the rows.

## The same recordings, compressed

Each whole recording was compressed and decompressed with ffmpeg 9.0.2, then read as before. Microphone 0, both
directions together. "v" marks the Opus speech mode. The settings are those of the
[compression study](audio-compression-2026-12-25.md).

Played alone, all four loudness settings together:

| Signal | Bytes | Sent | None | MP3 128 | MP3 64 | AAC 64 | Opus 64 | Opus 32 | Opus 24v | Opus 16v |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Cyrinx short control | 16 | 32 | 32 | 32 | 32 | 32 | 32 | 31 | 13 | 0 |
| ggwave fast | 16 | 32 | 28 | 32 | 32 | 32 | 30 | 26 | 24 | 17 |
| ggwave normal | 16 | 16 | 16 | 16 | 16 | 16 | 16 | 15 | 14 | 5 |
| Cyrinx short control | 140 | 32 | 32 | 32 | 32 | 32 | 32 | 11 | 0 | 0 |
| ggwave fast | 140 | 32 | 30 | 32 | 31 | 31 | 29 | 25 | 19 | 6 |
| aicodix QPSK 1/2 short | 128 | 32 | 32 | 32 | 32 | 31 | 28 | 17 | 16 | 9 |
| aicodix QAM16 1/2 normal | 1,024 | 32 | 16 | 16 | 16 | 14 | 12 | 0 | 0 | 0 |
| Cyrinx profile 17 | 768 | 16 | 13 | 13 | 0 | 0 | 0 | 0 | 0 | 0 |
| Cyrinx profile 14 | 2,816 | 32 | 28 | 26 | 0 | 0 | 0 | 0 | 0 | 0 |
| Cyrinx profile 11 | 5,376 | 32 | 14 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

Under speech or music, 16 sent each:

| Signal | Bytes | Against the programme | None | MP3 128 | MP3 64 | AAC 64 | Opus 64 | Opus 32 | Opus 24v | Opus 16v |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Cyrinx short control | 16 | equal | 16 | 16 | 16 | 16 | 15 | 14 | 4 | 0 |
| ggwave fast | 16 | equal | 15 | 16 | 15 | 14 | 15 | 13 | 12 | 5 |
| Cyrinx short control | 140 | equal | 16 | 16 | 16 | 16 | 16 | 6 | 0 | 0 |
| aicodix QPSK 1/2 short | 128 | equal | 10 | 10 | 10 | 10 | 9 | 6 | 3 | 0 |
| Cyrinx short control | 16 | 10 dB below | 16 | 16 | 13 | 12 | 14 | 11 | 2 | 0 |
| ggwave fast | 16 | 10 dB below | 3 | 7 | 7 | 8 | 4 | 1 | 3 | 1 |
| Cyrinx short control | 140 | 10 dB below | 15 | 15 | 11 | 10 | 9 | 0 | 0 | 0 |
| aicodix QPSK 1/2 short | 128 | 10 dB below | 3 | 3 | 3 | 3 | 2 | 2 | 2 | 0 |
| Cyrinx short control | 16 | 20 dB below | 13 | 12 | 7 | 7 | 8 | 2 | 0 | 0 |
| ggwave fast | 16 | 20 dB below | 1 | 1 | 1 | 1 | 1 | 0 | 0 | 0 |
| Cyrinx short control | 140 | 20 dB below | 7 | 6 | 2 | 3 | 2 | 0 | 0 | 0 |
| aicodix QPSK 1/2 short | 128 | 20 dB below | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

So a label under music or speech survives in a recording kept at 64 kbit/s or better if it is about as loud as the
programme. ggwave read slightly more after light compression than without it. Why was not looked into; it is a reason
not to read much into small differences in its counts.

## How the loudness was matched

- Every signal was given the same level with the K weighting of ITU-R BS.1770, which broadcasters use, over the 20 ms
  pieces in which it sounds. That is not the full broadcast measurement. At the loudest setting the peakiest signal
  reaches 80% of full scale. Less peaky signals could have been played louder than this test did.
- **They were equal in the files, not in the air.** At the listening phone aicodix arrived 1 to 10 dB weaker than
  Cyrinx's short sound. Weak phone speakers at the
  low pitches it uses, 0.3 to 2.7 kHz, may be the reason, but the test can't tell that from the microphones or the
  room. It says little about aicodix with other devices.
- From the loudest setting to the next, sounds fell by only 4 to 11 dB instead of 12, most of all
  from the Pixel. The phones probably hold back loud sound. The next step fell short for some signals too, by up to 3 dB.
  So all the loudness settings are nominal.
- At the quietest setting the recording was still 10 to 20 dB louder while the 16-byte Cyrinx sound played than in the
  quiet at its start, by the same measure. This garage was too quiet to find where the short messages stop working.

## The test

- Pixel 7a (volume 25 of 25) and Moto G (2026) (volume 15 of 15), lying still in one garage. The distance was not
  measured this time. It was 38 to 41 cm on 2026-12-02, and as far as anyone knows nobody has moved them.
- 2026-12-25, 05:29 to 06:15 UTC, in one pass: 104 pieces of up to 16 s in random order, the phones taking turns. All 14
  recordings were scored. Within a piece the messages have a fixed order.
- The recording phone used Android's unprocessed microphone source at 48 kHz. Every decoder got the same stretch of the
  recording, from 0.3 s before its message to 0.4 s after it.
- Hardware test app 0.1.0, SHA-256 `728b6516…`. Cyrinx decoder at `6eb9e00`, and `cae5d42` for the compressed recordings, ggwave 0.4.3, aicodix/modem `8fb4ea7`.
- Speech: LibriSpeech dev-clean, speaker 2277, chapter 149896, CC BY 4.0. Music: "Return to Wesnoth" by Mattias
  Westlund, CC BY-SA 4.0.
- A cell in the first two tables holds 2 to 8 tries. A difference of one or two means nothing.

[`side_by_side.py`](../../scratch/garage/side_by_side.py) builds, plays and scores the test. The rows and the plan are in
`scratch/garage/results/side-by-side-2026-12-25-*.gz`; the recordings are kept outside the repository. The rows
print as tables with:

```sh
.venv/bin/python scratch/garage/side_by_side.py report scratch/garage/results/side-by-side-2026-12-25-rows.jsonl.gz
```

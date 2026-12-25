# Cyrinx and other open source packages

Several free packages already send data by sound. This page says which one we would reach for in each of six
uses, and where Cyrinx is the wrong choice. It was written by the Cyrinx project, so check the reasons, not only
the ranks.

## How to read the evidence

Three kinds of evidence appear here, and they are not worth the same:

- **Measured** means real sound, with the package named, on devices we or the cited authors describe.
- **Simulated** means that we ran the real package on made-up rooms and real audio compression. No sound was
  played. A pass does not show that it works in a real room.
- **Claimed** means that the package's own page says so. We have not checked it.

The uses are ideas. Nobody has shown any of them working with Cyrinx, except swapping messages and small pictures
between two still phones in a garage.

## The short version

- **Two nearby devices that must confirm what they got:** Cyrinx is the best fit of these, though it is still research
  software.
- **A few bytes to anyone in earshot, on phones, in browsers or on small chips:** use ggwave. It runs in far
  more places and has examples for most of them.
- **A walkie-talkie or another narrow voice channel:** use Rattlegram or aicodix modem. Cyrinx does not fit there.
- **Sound that people should not hear:** not Cyrinx, whose only near-inaudible mode is [an old, slow
  one](LEGACY_TRANSPORT.md). ggwave, Quiet and SoniTalk have near-inaudible modes, and one of
  ggwave's was read at up to 20 m
  [by independent testers](#what-independent-testers-found).

## Ranked by use

Each rank is our judgment from the evidence beside it. "Rooms" are the 24 simulated ones
[described below](#the-same-test-for-every-package).

### 1. Put a label inside a recording

A phone plays a short burst, and every recorder in the room keeps the scene, date or place inside its own file.

| Rank | Package | Why |
|---|---|---|
| 1 | ggwave | The sturdiest when you cannot choose how the recording is compressed. *Simulated:* 16 bytes were read in 24 of 24 rooms after MP3 at 64 kbit/s, and in 19 after a 16 kbit/s speech setting |
| 2 | Cyrinx | Much shorter: 140 bytes in 1.15 s, where ggwave needs 9.26 s. *Simulated:* 24 of 24 after MP3 at 64, but **0 of 24** after the speech setting. There is no ready-made labelling tool yet |
| 3 | aicodix modem | 128 bytes in 1.09 s. *Simulated:* 22 of 24 after MP3 at 64, and 11 after the speech setting |

If you control the recorder and keep 64 kbit/s or better, Cyrinx comes first on speed. Nobody has tried any of them
under speech or music, or with a real recorder.

### 2. Label the channels of a mixing desk

A phone plays a different code into each microphone, and the desk names its channels and finds crossed cables.

| Rank | Package | Why |
|---|---|---|
| 1 | ggwave | A few bytes are enough, and it is ready to use. *Simulated:* 16 bytes in 1.83 s, read in 24 of 24 rooms |
| 2 | Cyrinx | *Simulated:* 16 bytes in 0.64 s, also 24 of 24. Faster, but there is more to build |
| 3 | aicodix modem | Not tried below 128 bytes, where it was read in 22 of 24 |

No package here has been tried with a mixing desk, or with several microphones hearing the same code.

### 3. Teach networking that a class can hear

Students listen to two devices connect, take turns and confirm, then try to jam or replay it.

| Rank | Package | Why |
|---|---|---|
| 1 | Cyrinx | Finding a device, taking turns and receipts are built in. *Measured* between two still Android phones in a garage |
| 2 | Quiet | It *claims* to carry ordinary TCP and UDP, which suits a networking class well. *Simulated:* its packets were often lost once there was a room: 8 of 24 at 16 bytes with its 7 kbps mode, 13 with its slower one |
| 3 | ggwave | Dependable one-way messages, but your students would have to write the replies and receipts. For an advanced class, that may be the point |

[Chirp](https://github.com/solst-ice/chirp) may be the easiest in a classroom, because it runs in a web page and
shows the tones. We found no licence in its repository, so it is not ranked as open source, and we have not
tested it. Several pairs of devices in one room have not been tried with Cyrinx.

### 4. Keep a synthesizer's settings inside the recording of a performance

A burst before the music holds the whole patch, perhaps several kilobytes. Playing it back restores the sound.

| Rank | Package | Why |
|---|---|---|
| 1 | Cyrinx | *Simulated,* with no room: its desk formats, 768 to 12,032 bytes at a time, were all read after MP3 at 192 kbit/s. In rooms, 2,816 bytes were read in 23 of 24 after MP3 at 128. **At MP3 64 none were** |
| 2 | aicodix modem | Smaller pieces but sturdier: *simulated,* 1,024 bytes were read in 11 of 24 rooms, and still in 11 after MP3 at 64 |
| 3 | Quiet | It *claims* 64 kbps by cable, which would suit this. We have not tested that mode |

This is the weakest ranking here. Nobody has tried any of them over a cable or on tape. amodem was also made for
cables, and *claims* up to 80 kbps.

### 5. Send text through an old lift's intercom

A deaf passenger holds a phone to the intercom and swaps texts with the operator.

| Rank | Package | Why |
|---|---|---|
| 1 | Rattlegram or aicodix modem | Made for narrow voice channels: 1.6 or 2.4 kHz wide. *Simulated:* aicodix modem's sturdiest size was read in 11 of 24 rooms after the 16 kbit/s speech setting |
| 2 | ggwave | *Simulated:* 19 of 24 after the same setting. But that setting passes higher tones than an old telephone line does, and the ggwave modes we tried reach above 6 kHz. It has lower ones that we did not try |
| 3 | minimodem | Its tones come from telephone modems, but it has no error correction or checksum, so it can show garbled text |
| Not suitable | Cyrinx | **0 of 24** after the speech setting. Its signals are far wider than a voice line |

No telephone, intercom or radio has been tried. Do not rely on any of these in an emergency.

### 6. Swap messages and small pictures between two devices

This is what Cyrinx is being built for, so we would expect it to come first.

| Rank | Package | Why |
|---|---|---|
| 1 | Cyrinx | *Measured* between two still phones in a garage: 18 of 18 messages confirmed, each picture of at most 5,361 bytes in 13 to 18 s. *Simulated:* 5,376 bytes one way were read in 22 of 24 rooms. Not shown with a moving device |
| 2 | ggwave | Fine for short texts. A picture of 5,000 bytes would take about five minutes at the 16 bytes a second it *claims* |
| 3 | Quiet | It *claims* 7 kbps, and Android code for connections. *Simulated:* 5,000 bytes were read whole in 3 of 24 rooms, without its resending |

## The same test for every package

**Simulated, no sound played.** The real programs sent one message through each of 24 made-up rooms, with the
microphone still and 0.23 to 2.8 m away. The numbers are messages read whole, out of 24.

| Package and setting | Bytes | Sound | No compression | MP3 64 | Opus 16, speech |
|---|---:|---:|---:|---:|---:|
| Cyrinx, short control sound | 16 | 0.64 s | 24 | 24 | 0 |
| ggwave, fast | 16 | 1.83 s | 24 | 24 | 19 |
| Quiet, `audible` | 16 | 0.24 s | 13 | 10 | 0 |
| amodem, 1 kbit/s | 16 | 0.76 s | 4 | 1 | 0 |
| minimodem, 300 baud | 16 | 0.55 s | 6 | 6 | 4 |
| Cyrinx, short control sound | 140 | 1.15 s | 24 | 24 | 0 |
| ggwave, fast | 140 | 9.26 s | 23 | 24 | 20 |
| aicodix, QPSK 1/2 short | 128 | 1.09 s | 22 | 22 | 11 |
| Quiet, `audible` | 140 | 1.72 s | 9 | 4 | 0 |
| amodem, 1 kbit/s | 140 | 1.75 s | 3 | 1 | 0 |
| minimodem, 1200 baud | 140 | 1.17 s | 6 | 5 | 0 |
| aicodix, QAM16 1/2 normal | 1,024 | 2.73 s | 11 | 11 | 0 |
| Cyrinx, profile 11 | 5,376 | 3.97 s | 22 | 0 | 0 |
| aicodix, QAM1024 2/3 normal | 5,472 | 4.10 s | 0 | 0 | 0 |
| Quiet, `audible-7k-channel-0` | 5,000 | 5.88 s | 3 | 0 | 0 |
| minimodem, 1200 baud | 5,000 | 41.67 s | 4 | 2 | 0 |
| amodem, 1 kbit/s | 5,000 | 41.39 s | 3 | 1 | 0 |

Read it with these in mind:

- **The rooms come from Cyrinx's own simulator,** and its developers chose what they are like. These rooms were not
  used to tune Cyrinx, but others of the same kind were.
- **The others ran as they come.** Quiet and minimodem can be tuned, and might do better.
- **The widths differ.** aicodix keeps to 2.4 kHz. Cyrinx's large formats spread over more than 16 kHz, which makes
  5,000 bytes in 4 s far easier.
- **Differences of one to three rooms mean nothing.**
- **Wrong messages count too.** minimodem has no checksum, so it hands over garbled text. In a longer test ggwave gave
  out 3 wrong messages in 1,352 tries. No Cyrinx message came out wrong.

[Every setting, version and result](research/open-source-modems-2026-12-25.md) ·
[more kinds of compression](research/audio-compression-2026-12-25.md)

## What independent testers found

The best outside evidence is about ggwave. [Putz and others](https://arxiv.org/abs/2602.02249) tested eight ways of
sending data by sound between phones in 2026, two of them ggwave's. They did not test Cyrinx or the other packages here.

- Its near-inaudible mode worked up to 20 m, and with café, station and market noise playing.
- Its audible mode worked only up to 1 m in the distance test, and ambient noise made it unusable.

**That is a warning about our own table.** In our simulated rooms the audible mode was read nearly every time, at up
to 2.8 m. So real places can be harder than our rooms, for Cyrinx too.

With real sound we have compared Cyrinx only with ggwave and minimodem, in June and July 2026, and only with a phone
touching the laptop. On a MacBook and an iPhone, Cyrinx 1.0 moved 36.47 kbps and ggwave's fastest mode 0.267, but one
sent large frames and the other a single 32-byte message. The recordings are not public. minimodem worked at 300 baud
there and failed at 600 and above. With a Pixel 7a its 1200 baud got 99.8% of the text right, while 600 and 2400
still failed. The [Cyrinx 1.0 paper](whitepaper/cyrinx-acoustic-link.pdf) has the details.

## The packages

Read from each project's own pages on 2026-12-25.

| Package | What it is for | Speed it claims | Runs on | Licence |
|---|---|---|---|---|
| [ggwave](https://github.com/ggerganov/ggwave) | Small amounts of data to anyone in earshot. Audible and near-inaudible modes. At most 140 bytes in a message of variable length | 8 to 16 bytes a second | C++, Python, JavaScript in a browser, iPhone, Android, small chips such as the ESP32 | MIT |
| [aicodix modem](https://github.com/aicodix/modem) | One-way bursts of data from a command line. Fits in 2.4 kHz of bandwidth | 128 bytes in 1.0 s, up to 6,816 bytes in 3.4 s, depending on how clean the sound is | C++ programs that read and write sound files | BSD Zero Clause style |
| [Rattlegram](https://github.com/aicodix/rattlegram) | Text messages over walkie-talkies, from the same author | Up to 170 bytes in about a second | Android and iPhone apps | Same |
| [Quiet](https://github.com/quiet/quiet) | Packets of data, and ordinary network connections (TCP and UDP) over sound | About 7 kbps by speaker, 64 kbps by cable | C, [Android](https://github.com/quiet/org.quietmodem.Quiet), [iPhone](https://github.com/quiet/QuietModemKit), [JavaScript](https://github.com/quiet/quiet-js), whose page says that Safari can send but not receive | BSD 3-Clause |
| [minimodem](https://github.com/kamalmostafa/minimodem) | Classic telephone modem tones, for a cable, a radio or air. It adds no error correction | Any rate you ask for; standard ones are 300 and 1,200 bits a second | Command line | GPL 3 or later |
| [amodem](https://github.com/romanz/amodem) | A file between two computers, by headset or cable, with a volume adjustment first | 1 to 80 kbps; the fastest needs the best sound, and the page describes a cable | Python command line | MIT |
| [Chirp by solst-ice](https://github.com/solst-ice/chirp) | Text and small files between two web pages, with optional encryption | 65 to 320 bits a second | Any recent browser | None found in the repository |
| [SoniTalk](https://github.com/fhstp/SoniTalk) | Short near-inaudible messages that ask the user's permission first | None on its page | Android | LGPL 3 |
| **Cyrinx** | Messages of bytes to kilobytes, with receipts, between two nearby devices. Research software | See [what is measured](RESULTS.md) | C, Swift for the Mac, Kotlin for Android. The iPhone path has not been tried with real sound. No browser and no small chips | Apache 2.0 |

[PairSonic](https://github.com/seemoo-lab/pairsonic) swaps contact details between Android phones using ggwave. It
is an app, so it is not ranked. Chirp and SoniTalk are listed from their pages only; we have not run them.


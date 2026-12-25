# Cyrinx and other open source packages

## In plain English

Several free packages already send data by sound. This page says which one we would reach for in each of six
uses, and where Cyrinx is the wrong choice. It was written by the Cyrinx project, so check the reasons, not only
the ranks. Signal terms and the numbered Cyrinx profiles are in the [glossary](GLOSSARY.md).

## How to read the evidence

Three kinds of evidence appear here, and they are not worth the same:

- **Measured** means real sound, with the package named, on devices we or the cited authors describe. *Measured in
  the garage* means [one test](#the-same-test-with-real-sound) with two phones lying still in one room.
- **Simulated** means that we ran the real package on made-up rooms and real audio compression. No sound was
  played. A pass does not show that it works in a real room.
- **Claimed** means that the package's own page says so. We have not checked it.

The uses are ideas. Nobody has shown any of them working with Cyrinx, except swapping messages and small pictures
between two phones in a garage.

## The short version

- **Two nearby devices that must confirm what they got:** Cyrinx is the best fit of these, though it is still research
  software.
- **A few bytes to anyone in earshot, on phones, in browsers or on small chips:** use ggwave. It runs in far
  more places and has examples for most of them.
- **A walkie-talkie or another narrow voice channel:** look at Rattlegram or aicodix modem, which are designed for it.
  We tested no radio or telephone. Cyrinx does not fit there.
- **Sound that people should not hear:** not Cyrinx. Its messaging is audible. It has only [an old, slow
  near-inaudible interface](LEGACY_TRANSPORT.md) and [a one-way experiment](ULTRASONIC_BAND.md) that apps cannot use.
  ggwave, Quiet and SoniTalk offer near-inaudible modes, and ggwave's was read at up to 20 m
  [by independent testers](#what-independent-testers-found).

## Ranked by use

Each rank is our judgment from the evidence beside it. "Rooms" are the 24 simulated ones
[described below](#the-same-test-for-every-package). "MP3 at 64" means a recording compressed to 64 kbit/s; it is not
the speed of the data. "The speech setting" is Opus at 16 kbit/s, which is heavy compression. "Sound" is how long one
burst lasts, without any connecting or confirming.

### 1. Put a label inside a recording

A phone plays a short burst, and every recorder in the room keeps the scene, date or place inside its own file.

If you cannot choose how the recording is compressed:

| Rank | Package | Why |
|---|---|---|
| 1 | ggwave | The sturdiest under compression. *Simulated:* 140 bytes, 9.26 s of sound, read in 24 of 24 rooms after MP3 at 64 and in 20 after the speech setting. *Measured in the garage:* 31 and 6 of 32; with 16 bytes, 32 and 17 |
| 2 | aicodix modem | *Simulated:* 128 bytes, 1.09 s, 22 of 24 after MP3 at 64 and 11 after the speech setting. *Measured in the garage:* 32 and 9 of 32 |
| 3 | Cyrinx | *Simulated:* 140 bytes, 1.15 s, 24 of 24 after MP3 at 64, but **0 of 24** after the speech setting. *Measured in the garage:* 32 and **0** of 32; with 16 bytes, also 32 and 0 |

If you know that the recording is kept at 64 kbit/s or better, all three are good candidates for a label played in a
quiet moment: *measured in the garage,* each was read in 31 or 32 of 32 tries after MP3 at 64. Cyrinx is our **provisional**
first choice for short labels, for two reasons: its sound is shorter than ggwave's, and it was read more often when speech
or music played at the same time.

| *Measured in the garage,* after MP3 at 64 | Bytes | Sound | Alone | With equally loud speech or music | About 10 dB louder | About 20 dB louder |
|---|---:|---:|---:|---:|---:|---:|
| Cyrinx | 16 | 0.64 s | 32 of 32 | 16 of 16 | 13 | 7 |
| ggwave, fast | 16 | 1.83 s | 32 of 32 | 15 of 16 | 7 | 1 |
| Cyrinx | 140 | 1.15 s | 32 of 32 | 16 of 16 | 11 | 2 |
| aicodix modem | 128 | 1.09 s | 32 of 32 | 10 of 16 | 3 | 0 |

Why only provisional: the packages met different passages of the speech and music, aicodix's sound reached the other phone 1
to 10 dB weaker, and it was one garage with two still phones. ggwave has much more to start from.

With speech or music 20 dB louder than the label none of them was dependable, so play a label in a pause if you can.

Cyrinx has no ready-made labelling tool. The recordings were compressed on a computer afterwards. Nobody has tried a
phone's own voice memo app, which also processes the sound.

### 2. Label the channels of a mixing desk

A phone plays a different code into each microphone, and the desk names its channels and finds crossed cables.

| Rank | Package | Why |
|---|---|---|
| 1, shared | ggwave | *Simulated:* 16 bytes in 1.83 s, read in 24 of 24 rooms. *Measured in the garage:* 28 of 32 in its fast mode, with all four misses at the loudest setting, and 16 of 16 in its normal mode, 2.41 s. Its page lists examples for phones, browsers and small chips to start from |
| 1, shared | Cyrinx | *Simulated:* 16 bytes in 0.64 s, also 24 of 24. *Measured in the garage:* 32 of 32, and sturdier than ggwave under speech or music. Quicker for each microphone, but with less to start from |
| 3 | aicodix modem | Not tried below 128 bytes. There it was read in 22 of 24 simulated rooms, and in 32 of 32 tries in the garage |

Neither has a tool for this. None has been tried with a mixing desk, or with several microphones hearing the same code.

### 3. Teach networking that a class can hear

Students listen to two devices connect, take turns and confirm, then try to jam or replay it.

| Rank | Package | Why |
|---|---|---|
| 1 | Cyrinx | Finding a device, taking turns and receipts are built in. That link was *measured* between two still Android phones in a garage; the lesson itself is only proposed |
| 2 | Quiet | It *claims* to carry ordinary TCP and UDP, which suits a networking class well. *Simulated:* its packets were often lost once there was a room: 8 of 24 at 16 bytes with its 7 kbps mode, 13 with its slower one |
| 3 | ggwave | Dependable one-way messages, but your students would have to write the replies and receipts. For an advanced class, that may be the point |

[Chirp](https://github.com/solst-ice/chirp) may be the easiest in a classroom, because it runs in a web page and
shows the tones. We found no licence in its repository, so it is not ranked as open source, and we have not
tested it. Nobody has tried a lesson, jamming, replaying, or several pairs in one room with Cyrinx.

### 4. Keep a synthesizer's settings inside the recording of a performance

A burst before the music holds all the settings of a sound, perhaps a few kilobytes. Playing it back restores them.

| Rank | Package | Why |
|---|---|---|
| 1, provisionally | Cyrinx | For settings of up to about 2,800 bytes in a good recording. *Simulated:* 2,816 bytes were read in 23 of 24 rooms after MP3 at 128 kbit/s. Larger pieces did worse: 5,376 bytes in 15, 12,032 bytes in 6. *Measured in the garage,* also after MP3 at 128: 2,816 bytes in 26 of 32 tries, and 5,376 bytes in none. **At MP3 64 none were read,** in either test |
| 2 | aicodix modem | Smaller pieces but sturdier: *simulated,* 1,024 bytes were read in 11 of 24 rooms, and still in 11 after MP3 at 64. *Measured in the garage:* 16 of 32 without compression and after MP3 at 128 or 64, every time from one phone and never from the other |
| 3 | Quiet | It *claims* 64 kbps by cable, which would suit this. We have not tested that mode |

This is the weakest ranking here. Nobody has restored a synthesizer this way with any of them, and none was tried over a
cable or on tape. In simulation we did not test the others at MP3 128. amodem was also made for cables, and *claims* up to 80 kbps.

### 5. Send text through an old lift's intercom or a walkie-talkie

A deaf passenger holds a phone to the intercom and swaps texts with the operator.

**There is no ranking here, because no intercom, telephone or radio was tested. Do not rely on any of these in an
emergency.** These are candidates, from how they are designed:

| Package | Why it might suit |
|---|---|
| Rattlegram and aicodix modem | Made for narrow voice channels, 1.6 and 2.4 kHz wide. We did not run Rattlegram. *Simulated:* aicodix modem's sturdiest size was read in 11 of 24 rooms after the speech setting |
| ggwave | *Simulated:* 19 of 24 with 16 bytes after the speech setting. But that setting passes higher tones than an old telephone line does, and the ggwave modes that we tried reach above 6 kHz. It has lower ones that we did not try |
| minimodem | Its tones come from telephone modems, but it has no error correction or checksum, so it can show garbled text |
| Cyrinx | **Not a candidate.** Nothing was read after the speech setting, simulated or in the garage. Its signals are far wider than a voice line |

### 6. Swap messages and small pictures between two devices

This is what Cyrinx is being built for, so we would expect it to come first.

| Rank | Package | Why |
|---|---|---|
| 1 | Cyrinx | It is the only one here for which we have evidence. *Measured* between two still phones in a garage: 176 of 176 messages of 40 to 5,000 bytes confirmed, a text in about 3 s and 5,000 bytes in about 12 s. A single large sound is less certain than that: 5,376 bytes one way were read whole in 22 of 24 *simulated* rooms, but in only 14 of 32 tries *in the garage,* so resending what is missing matters. Not shown with a moving device |
| Not ranked | ggwave | Good for short texts. A picture must be cut into messages of at most 140 bytes, and your app must find and resend the missing ones. At the 16 bytes a second it *claims*, 5,000 bytes are over five minutes of sound |
| Not ranked | Quiet | It *claims* 7 kbps and has Android code for connections. *Simulated:* 5,000 bytes were read whole in 3 of 24 rooms. Its resending was not tested |

The Cyrinx times come from [a trial of the link](research/garage-quick-turns-2026-12-25.md) that the sample chat app
also uses. The app itself sent 14 pictures of 5 to 21 kilobytes, all confirmed. The `SoundMessenger` library for
other apps [ran between the same phones](research/message-library-garage-2026-12-25.md): all messages of 14 runs were
confirmed, with 5,000 bytes in 8 to 27 s.

## The same test for every package

**Simulated, no sound played.** We ran Cyrinx and five other packages. Each real program sent one message through each
of 24 made-up rooms, with the microphone still and 0.23 to 2.8 m away. The numbers are messages read whole, out of 24.
They come from [this record](research/open-source-modems-2026-12-25.md). Rattlegram, Chirp and SoniTalk were not run.

| Package and setting | Bytes | Sound | No compression | After MP3 at 64 kbit/s | After Opus at 16 kbit/s, speech |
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
- **There are too few rooms** to tell packages apart by one to three of them.
- **Wrong messages are not in the table.** minimodem has no checksum, so it hands over garbled text. In
  [a separate test](research/audio-compression-2026-12-25.md) ggwave gave out 3 wrong messages in 1,352 tries. No Cyrinx
  message came out wrong.

[Every setting, version and result](research/open-source-modems-2026-12-25.md) ·
[more kinds of compression](research/audio-compression-2026-12-25.md)

## The same test with real sound

**Measured, by Cyrinx's own developers, in one garage.** On 2026-12-25 a Pixel 7a and a Moto G, both lying still, played
the same kinds of messages to each other with three of the packages, set equally loud in the sound files. The numbers
are messages read whole, at the main microphone, over four loudness settings and both directions.

| Package and setting | Bytes | Sound | No compression | After MP3 at 64 kbit/s | After Opus at 16 kbit/s, speech |
|---|---:|---:|---:|---:|---:|
| Cyrinx, short control sound | 16 | 0.64 s | 32 of 32 | 32 | 0 |
| ggwave, fast | 16 | 1.83 s | 28 of 32 | 32 | 17 |
| Cyrinx, short control sound | 140 | 1.15 s | 32 of 32 | 32 | 0 |
| ggwave, normal | 16 | 2.41 s | 16 of 16 | 16 | 5 |
| ggwave, fast | 140 | 9.26 s | 30 of 32 | 31 | 6 |
| aicodix, QPSK 1/2 short | 128 | 1.09 s | 32 of 32 | 32 | 9 |
| aicodix, QAM16 1/2 normal | 1,024 | 2.73 s | 16 of 32 | 16 | 0 |
| Cyrinx, profile 14 | 2,816 | 4.22 s | 28 of 32 | 0 | 0 |
| Cyrinx, profile 11 | 5,376 | 3.97 s | 14 of 32 | 0 | 0 |
| aicodix, QAM1024 2/3 normal | 5,472 | 4.10 s | 0 of 16 | 0 | 0 |

With speech or music playing over the message, from the same phone, and **no compression**:

| Package and setting | Bytes | As loud as the speech or music | About 10 dB quieter | About 20 dB quieter |
|---|---:|---:|---:|---:|
| Cyrinx, short control sound | 16 | 16 of 16 | 16 | 13 |
| ggwave, fast | 16 | 15 of 16 | 3 | 1 |
| Cyrinx, short control sound | 140 | 16 of 16 | 15 | 7 |
| aicodix, QPSK 1/2 short | 128 | 10 of 16 | 3 | 0 |

**Where Cyrinx did poorly:** nothing it sent survived the speech setting; none of its larger messages survived MP3 at
64; and its largest arrived whole in fewer than half of the tries, mostly failing at the quieter settings.

- **One room, one placement, two phones, no movement.** Differences of one or two tries mean nothing.
- **The levels against speech and music are nominal,** and the packages did not all meet the same passages of it.
- **The garage was too quiet** to find where the short messages stop working.
- **aicodix arrived 1 to 10 dB weaker** than Cyrinx's short sound, perhaps because phone speakers are weak at the low
  pitches it uses. Other devices may suit it better.
- **ggwave read slightly more after light compression** than without it. We don't know why.
- None of the three gave out a wrong message.

[Every setting, number and doubt](research/side-by-side-garage-2026-12-25.md)

## What independent testers found

The best outside evidence is about ggwave. [Putz and others](https://arxiv.org/abs/2602.02249) tested eight ways of
sending data by sound between phones in 2026, two of them ggwave's. They did not test Cyrinx or the other packages here.

- Its near-inaudible mode worked up to 20 m, and with café, station and market noise playing (sections 6.3 and 6.5).
- Its audible mode worked only up to 1 m in the distance test, and ambient noise made it unusable (the same sections).

**That is a warning about our own table.** In our simulated rooms the audible mode was read nearly every time, at up
to 2.8 m, and in our garage too. So real places can be harder than ours, for Cyrinx as well.

Before [the garage test](#the-same-test-with-real-sound) we had compared Cyrinx with real sound only with ggwave and
minimodem, in the summer of 2026.

**With the phone touching the laptop:** on a MacBook and an iPhone, Cyrinx 1.0 moved 36.47 kbps and ggwave's fastest
mode 0.267, but one sent large frames and the other a single 32-byte message. The recordings are not public.
minimodem worked at 300 baud there and failed at 600 and above. With a Pixel 7a its 1200 baud got 99.8% of the text right, while 600 and 2400
still failed. The [Cyrinx 1.0 paper](whitepaper/cyrinx-acoustic-link.pdf) has the details.

**With the phone on the desk beside the laptop, ggwave won.** It worked at 89, 133 and 267 bits a second, and the
fast Cyrinx formats tried there recovered nothing ([entry 13](NEGATIVE_FINDINGS.md)). Cyrinx's newer desk formats and
its short control sound were made after that, and are the ones in the garage test.

## The packages

Speeds, platforms and licences of the others are as each project's own pages give them, read on 2026-12-25.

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
| **Cyrinx** | Messages of bytes to kilobytes, with receipts, between two nearby devices. Research software | See [what is measured](RESULTS.md) | C, Swift for the Mac, Kotlin for Android. The new two-way link has not been tried on a real iPhone. No browser and no small chips | Apache 2.0 |

[PairSonic](https://github.com/seemoo-lab/pairsonic) swaps contact details between Android phones using ggwave. It
is ggwave in another app, so it is not listed separately. We have not run Rattlegram, Chirp or SoniTalk.


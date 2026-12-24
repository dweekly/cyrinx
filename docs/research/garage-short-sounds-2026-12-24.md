# Short sounds between two phones in a garage, 2026-12-24

## In plain English

Two phones that have never met send each other a short text by sound, and each confirms what it got.
How long does that take, and how much of it is saved by using short sounds for the small messages
that run a connection ("I am here", "your turn", "got it")? This records a day of attempts between a
Pixel 7a and a Moto G, both lying still in one garage.

**Every one of the 43 cold starts in the three main series passed**, and so did all five
conversations. In smaller sets on earlier builds that morning, 3 of 21 came in after the 90-second
limit ([below](#the-same-day-before-these-series)). A cold start means that both apps start from
nothing, connect, and each sends one 40-byte text.

| What ran | Starts | Both texts confirmed after, median (range) |
|---|---:|---:|
| Default settings, full volume | 6 of 6 | 57.5 s (53.2 to 63.6) |
| Short sounds, full volume (PR #297) | 12 of 12 | 19.0 s (12.2 to 51.0) |
| The same, speaking up once it is quiet (PR #301) | 7 of 7 | 14.0 s (11.0 to 18.1) |
| The same, with receipt, text and turn in one sound (PR #304) | 6 of 6 | 12.6 s (11.6 to 18.0) |
| PR #304, about half volume | 6 of 6 | 12.4 s (10.9 to 15.7) |
| Default settings, about half volume | 6 of 6 | 57.8 s (53.2 to 64.3) |

- **On an open connection a text was confirmed about 3 seconds after sending** (PR #304, 36 of 36
  texts, 2.6 to 3.5 s). Before PR #301 it took 6 seconds for the phone that opened the connection and
  14 for the other.
- **Half volume cost nothing here.** No complete sound was lost with either kind, so these runs do not
  show where either one starts to fail.
- **One text waited 3.5 seconds too long**, because the phone took the end of its own sound for the
  start of a long one. Replaying the recording reproduces it, and a fix (PR #319) removes the wait in
  the replay.
- **Finding each other is still the uneven part.** The slowest start, 51 s, was one in which both
  phones called at the same moment twice.

**The short sounds are not the default on `main`** as of this writing (`9c0d622a`). An app has to ask
for them, on both ends. PR #310 proposes to make them the default.

**What this does not show:** any other room, any other distance, a phone that moves or is held, an
iPhone, a Mac, a noisy place, or a text longer than 40 bytes. There are 6 to 12 starts per row, so a
failure that happens once in twenty would probably not have been seen.

## What was the same all day

- **Phones:** a Pixel 7a (Android 17) and a Moto G (2026) (Android 16), driven over USB by a Mac that
  plays and records nothing itself.
- **Placement:** one garage desk. As far as anyone knows nobody had moved either phone since
  2026-11-30. Acoustic ranging on 2026-12-02 put them 38 to 41 cm apart
  ([study](cold-start-matrix-2026-12-02.md)). The distance was not measured again on this day.
- **Volume:** full, 25 of 25 on the Pixel and 15 of 15 on the Moto, except in the half-volume series.
- **App:** the Android hardware test app, debug build. Every attempt recorded the hash of the app
  installed on each phone, and within each series it was the hash listed below.
- **Recordings:** both microphones of both phones, for the whole of every attempt.

### Settings

| | Short sounds | Default settings |
|---|---|---|
| Small messages travel in | one compact control frame of 0.64 s, or 0.81 s for the longer ones | a whole data frame, 4.2 s |
| A 40-byte text travels in | one compact frame of 1.15 s | an announcement and a data frame, 4.2 s each |
| How it is chosen | by hand: `--bearer mfsk --geometry 4`, both phones | nothing set |
| Data format sent | profile 14 (the phone default) | profile 14 |
| Data format listened for | profile 14 only, set by hand | profiles 12 and 14 (the default) |
| Default on `main` at `9c0d622a` | no | yes |

So the two columns differ in two settings, not one. For short texts only the first should matter,
since with short sounds no data frame is sent.

### One cold start

1. 20 seconds with nothing played by either phone.
2. Both links are started, one phone up to 10 seconds after the other. The differences and which phone
   goes first were fixed beforehand. The difference that really happened is taken from the logs.
3. As soon as a phone is connected it sends one reliable 40-byte text.
4. The links run on for 45 seconds after their last receipt.

**Time zero** is the start of the second phone's link. **An attempt passes** when both texts arrive
byte for byte and both receipts are back within 90 seconds. The first default series allowed 150, but
all six of its attempts were also inside 90. The rules, order and limits were written down before the
first attempt of each series. No setting was changed between attempts to improve a number.

"**Opener**" is the phone that asked for the connection. The link decides which one that is. It
matters because the opener has the first turn to speak.

Sound times come from decoding both recordings afterwards. A repeat is a request, acceptance, text or
receipt that was sent again. **There was none in any cold start on this page.**

"**Mac load**" is the one-minute load average of the Mac when the attempt started. A `*` marks
attempts that began above the limit of 24 after waiting a minute for it to fall. The Mac starts the
apps and copies the files. The phones do the sound and the decoding, and nothing in the results
follows the load.

## Series 1: short sounds against the defaults, 09:18 to 10:31

- **Build:** `d466f8e0` (PR #297, since merged), unmodified. App SHA-256 `a91e5e85…`.
- **Order:** T is short sounds, D is default settings; one D at a random place in every three attempts.
- **Limit:** D attempts were allowed 150 seconds.

| Seconds, median (range) | Short sounds, 12 starts | Defaults, 6 starts |
|---|---:|---:|
| Passed | 12 of 12 | 6 of 6 |
| Both connected | 12.7 (6.2 to 44.7) | 21.5 (19.3 to 29.6) |
| First receipt | 15.2 (8.5 to 47.1) | 36.0 (33.7 to 44.3) |
| Both receipts | 19.0 (12.2 to 51.0) | 57.5 (53.2 to 63.6) |
| Opener, send to receipt | 4.5 (4.4 to 4.5) | 19.1 (18.9 to 19.1) |
| Other phone, send to receipt | 6.1 (6.0 to 6.3) | 33.4 (33.3 to 37.8) |

The three slowest short-sound starts (T-1, T-6, T-12) are the ones in which both phones called at the
same moment, so that neither heard the other. After such a clash both waited many seconds before
calling again. The other phone's text took about 4 seconds longer in D-3 and D-5 than in the other
default starts. Why was not looked into.

| Attempt | Began | First phone | Start difference (s) | Opener | Result | Mac load | Connected (s) | First receipt (s) | Both receipts (s) | Opener: send to receipt (s) | Other: send to receipt (s) | Both sounding at once | Archive |
|---|---|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| T-1 | 09:18 | Pixel | 2.8 | Pixel | pass | 20 | 23.9 | 26.2 | 30.0 | 4.4 | 6.0 | 1 | `T-1-20261224-091806` |
| T-2 | 09:21 | Moto | 4.7 | Pixel | pass | 12 | 6.2 | 8.5 | 12.2 | 4.5 | 6.1 | 0 | `T-2-20261224-092107` |
| D-1 | 09:24 | Pixel | 8.2 | Moto | pass | 80* | 20.9 | 35.2 | 54.4 | 19.0 | 33.3 | 0 | `D-1-20261224-092414` |
| T-3 | 09:29 | Pixel | 9.3 | Moto | pass | 34* | 14.4 | 16.8 | 20.7 | 4.5 | 6.3 | 0 | `T-3-20261224-092929` |
| D-2 | 09:33 | Moto | 6.1 | Moto | pass | 38* | 29.6 | 44.3 | 63.6 | 19.0 | 33.5 | 0 | `D-2-20261224-093340` |
| T-4 | 09:38 | Pixel | 10.1 | Pixel | pass | 39* | 14.1 | 16.5 | 20.2 | 4.5 | 6.1 | 0 | `T-4-20261224-093857` |
| T-5 | 09:43 | Moto | 8.4 | Moto | pass | 33* | 13.6 | 16.0 | 19.8 | 4.5 | 6.1 | 0 | `T-5-20261224-094308` |
| T-6 | 09:47 | Moto | 1.9 | Moto | pass | 21 | 24.0 | 26.4 | 30.2 | 4.4 | 6.1 | 1 | `T-6-20261224-094717` |
| D-3 | 09:50 | Moto | 4.2 | Pixel | pass | 30* | 22.3 | 37.1 | 60.7 | 19.1 | 37.8 | 0 | `D-3-20261224-095056` |
| D-4 | 09:56 | Pixel | 10.0 | Pixel | pass | 33* | 22.2 | 36.8 | 56.1 | 19.1 | 33.3 | 0 | `D-4-20261224-095607` |
| T-7 | 10:01 | Moto | 0.1 | Moto | pass | 22 | 6.6 | 9.0 | 12.8 | 4.4 | 6.2 | 0 | `T-7-20261224-100118` |
| T-8 | 10:04 | Moto | 3.7 | Pixel | pass | 26* | 6.8 | 9.2 | 13.0 | 4.5 | 6.1 | 0 | `T-8-20261224-100443` |
| T-9 | 10:08 | Pixel | 7.4 | Moto | pass | 25* | 7.0 | 9.5 | 13.3 | 4.5 | 6.2 | 0 | `T-9-20261224-100845` |
| D-5 | 10:12 | Pixel | 0.1 | Pixel | pass | 39* | 20.7 | 35.1 | 59.0 | 19.1 | 37.7 | 0 | `D-5-20261224-101256` |
| T-10 | 10:18 | Moto | 6.6 | Moto | pass | 33* | 11.8 | 14.3 | 18.1 | 4.5 | 6.2 | 0 | `T-10-20261224-101801` |
| T-11 | 10:22 | Pixel | 5.6 | Pixel | pass | 22 | 9.9 | 12.3 | 16.1 | 4.5 | 6.2 | 0 | `T-11-20261224-102202` |
| D-6 | 10:25 | Moto | 2.1 | Pixel | pass | 18 | 19.3 | 33.7 | 53.2 | 18.9 | 33.3 | 0 | `D-6-20261224-102506` |
| T-12 | 10:29 | Pixel | 1.0 | Moto | pass | 23 | 44.7 | 47.1 | 51.0 | 4.5 | 6.3 | 2 | `T-12-20261224-102907` |

## Series 2: speaking up, and one sound per turn, 11:01 to 11:44

Two changes to how the phones take turns, each built on series 1:

- **S, "speaking up"** (`923f7aa1`, PR #301): the phone that did not open the connection may speak once
  it has been quiet, instead of waiting to be offered a turn. Calls are also spaced differently.
  App SHA-256 `60dfaf4c…`.
- **B, "one sound per turn"** (`793ede91`, PR #304): S, and a receipt, a text and the change of turn
  travel in one sound. App SHA-256 `cb86bcdc…`.

Both apps are the library exactly at that commit plus the two commits of PR #305, which add a test
command and leave the library alone. Both pull requests have been merged since.

S and B alternated (S-1, B-1, S-2, …), with the app installed again before every attempt. The start
differences are those of T-1 to T-10. Ten of each were planned. **7 of S and 6 of B ran.** The series
stopped when the Pixel asked whether to send the test app to Google for a check, which held up the next
install. Nobody was there to answer, the question was left alone, and the rest of the series was
dropped. No attempt had failed.

| Seconds, median (range) | S, 7 starts | B, 6 starts | Series 1, T-1 to T-10 |
|---|---:|---:|---:|
| Passed | 7 of 7 | 6 of 6 | 10 of 10 |
| Both connected | 8.4 (5.5 to 12.5) | 7.3 (6.3 to 12.2) | 12.7 (6.2 to 24.0) |
| First receipt | 10.6 (7.5 to 14.6) | 8.7 (7.7 to 13.8) | 15.2 (8.5 to 26.4) |
| Both receipts | 14.0 (11.0 to 18.1) | 12.6 (11.6 to 18.0) | 19.0 (12.2 to 30.2) |
| Opener, send to receipt | 4.0 (3.8 to 7.4) | 3.2 (3.2 to 3.4) | 4.5 (4.4 to 4.5) |
| Other phone, send to receipt | 5.6 (5.5 to 5.8) | 5.3 (5.2 to 5.7) | 6.1 (6.0 to 6.3) |
| First connection request to both receipts | 9.4 (9.3 to 13.0) | 9.2 (9.0 to 9.7) | 10.6 (10.4 to 10.7) |
| Sounds in that time | 8 | 6 | 8 |

Series 1 ran an hour or more earlier and is not alternated with these, so a change in the room would
not cancel out of that column. The gain in connecting has few attempts behind it. The gain after
connecting is steadier, because those times hardly vary.

| Attempt | Began | First phone | Start difference (s) | Opener | Result | Mac load | Connected (s) | First receipt (s) | Both receipts (s) | Opener: send to receipt (s) | Other: send to receipt (s) | Both sounding at once | Archive |
|---|---|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| S-1 | 11:01 | Pixel | 2.8 | Pixel | pass | 8 | 8.4 | 10.6 | 14.0 | 4.0 | 5.6 | 0 | `S-1-20261224-110128` |
| B-1 | 11:04 | Pixel | 2.8 | Moto | pass | 3 | 8.3 | 9.7 | 13.6 | 3.2 | 5.3 | 0 | `B-1-20261224-110428` |
| S-2 | 11:07 | Moto | 4.7 | Pixel | pass | 9 | 7.1 | 9.3 | 12.8 | 4.0 | 5.6 | 0 | `S-2-20261224-110730` |
| B-2 | 11:10 | Moto | 4.7 | Pixel | pass | 11 | 6.3 | 7.7 | 11.6 | 3.2 | 5.2 | 0 | `B-2-20261224-111033` |
| S-3 | 11:13 | Pixel | 9.2 | Pixel | pass | 12 | 5.5 | 7.5 | 11.0 | 3.8 | 5.5 | 0 | `S-3-20261224-111353` |
| B-3 | 11:17 | Pixel | 9.2 | Moto | pass | 6 | 6.8 | 8.2 | 12.2 | 3.2 | 5.3 | 0 | `B-3-20261224-111702` |
| S-4 | 11:20 | Pixel | 10.1 | Moto | pass | 13 | 5.5 | 7.7 | 11.1 | 3.9 | 5.6 | 0 | `S-4-20261224-112010` |
| B-4 | 11:23 | Pixel | 10.1 | Pixel | pass | 15 | 7.5 | 9.0 | 12.9 | 3.2 | 5.4 | 0 | `B-4-20261224-112327` |
| S-5 | 11:26 | Moto | 8.3 | Moto | pass | 14 | 9.0 | 11.2 | 14.7 | 3.9 | 5.6 | 0 | `S-5-20261224-112636` |
| B-5 | 11:29 | Moto | 8.4 | Moto | pass | 19 | 7.1 | 8.5 | 12.3 | 3.2 | 5.2 | 0 | `B-5-20261224-112943` |
| S-6 | 11:33 | Moto | 2.0 | Moto | pass | 52* | 12.5 | 14.6 | 18.1 | 4.0 | 5.5 | 1 | `S-6-20261224-113337` |
| B-6 | 11:37 | Moto | 1.9 | Pixel | pass | 23 | 12.2 | 13.8 | 18.0 | 3.4 | 5.7 | 1 | `B-6-20261224-113749` |
| S-7 | 11:41 | Moto | 0.2 | Moto | pass | 13 | 9.2 | 11.4 | 15.0 | 7.4 | 5.8 | 0 | `S-7-20261224-114126` |

## Conversations on one open connection

After the two opening texts, 40-byte texts alternate between the phones. Each is sent a set time after
the other phone's text arrived: 3 seconds, as if a person typed a short answer, or at once.

| Seconds, median (range) | Series 1 build, 3 s pause (H-1) | Series 1 build, no pause (H-2) | One sound per turn, 3 s pause (HB-1 to HB-3) |
|---|---:|---:|---:|
| Texts confirmed | 10 of 10 | 10 of 10 | 36 of 36 |
| Opener, send to receipt | 6.2 (6.1 to 6.3) | 6.2 (6.2 to 7.1) | 3.0 (2.9 to 3.5) |
| Other phone, send to receipt | 13.8 (12.9 to 13.8) | 6.2 (6.2 to 7.0) | 2.7 (2.6 to 2.9) |
| Opener, send to arrival | 3.8 (3.7 to 3.8) | 3.8 (3.8 to 4.7) | 1.6 (1.5 to 2.1) |
| Other phone, send to arrival | 11.4 (10.6 to 11.5) | 3.7 (3.7 to 3.8) | 1.3 (1.2 to 1.4) |

- **H-1 and H-2** (10:33 and 10:39): the library of series 1, `d466f8e0`, with a change to the test
  app's own command so that it can send more than one text. App SHA-256 `7f9f531e…`. One run each.
- **HB-1 to HB-3** (12:50, 12:56, 13:02): build B of series 2, twelve texts each. The Pixel started
  first in the first and third, the Moto in the second. The Pixel opened HB-1 and the Moto the other
  two. H-1 and HB-1 began with the Mac above its load limit.
- Three conversations with build S were planned and dropped after the install question above.
- No two sounds overlapped in HB-1 to HB-3.

| Conversation | Phone | Role | Send to receipt, in order (s) | Send to arrival, in order (s) |
|---|---|---|---|---|
| H-1 | Pixel | other | 12.9, 13.6, 13.8, 13.8, 13.8 | 10.6, 11.2, 11.4, 11.5, 11.4 |
| H-1 | Moto | opener | 6.2, 6.2, 6.3, 6.1, 6.2 | 3.8, 3.8, 3.8, 3.7, 3.8 |
| H-2 | Pixel | opener | 6.2, 6.2, 6.2, 7.1, 6.2 | 3.8, 3.8, 3.9, 4.7, 3.8 |
| H-2 | Moto | other | 6.2, 6.2, 7.0, 6.2, 6.2 | 3.8, 3.7, 3.7, 3.8, 3.7 |

| Conversation | Phone | Role | Send to receipt, in order (s) | Send to arrival, in order (s) |
|---|---|---|---|---|
| HB-1 | Pixel | opener | 3.1, 3.5, 3.0, 3.1, 3.1, 3.1 | 1.6, 2.1, 1.6, 1.7, 1.6, 1.6 |
| HB-1 | Moto | other | 2.9, 2.6, 2.6, 2.6, 2.6, 2.6 | 1.2, 1.2, 1.2, 1.2, 1.2, 1.2 |
| HB-2 | Pixel | other | 2.6, 2.7, 2.9, 2.7, 2.7, 2.9 | 1.3, 1.3, 1.3, 1.3, 1.4, 1.2 |
| HB-2 | Moto | opener | 2.9, 3.0, 3.0, 3.1, 3.0, 3.0 | 1.5, 1.6, 1.5, 1.6, 1.5, 1.5 |
| HB-3 | Pixel | other | 2.7, 2.6, 2.6, 2.6, 2.9, 2.9 | 1.3, 1.3, 1.3, 1.3, 1.3, 1.3 |
| HB-3 | Moto | opener | 3.1, 3.0, 2.9, 3.0, 2.9, 3.0 | 1.7, 1.5, 1.5, 1.5, 1.5, 1.6 |

## Series 3: about half volume, 13:09 to 14:12

- **Build:** B of series 2 (`793ede91` with PR #305) for every attempt, not installed again in between.
- **Volume:** Pixel 13 of 25 and Moto 8 of 15, the lower level of the
  [December 2 study](cold-start-matrix-2026-12-02.md). The script set it, read it back and restored it
  in every attempt.
- **K** is short sounds, **W** is default settings. The start differences are those of T-1 to T-6, the
  same for K and W.

| Seconds, median (range) | K, short sounds, 6 starts | W, default settings, 6 starts |
|---|---:|---:|
| Passed | 6 of 6 | 6 of 6 |
| Both connected | 7.0 (5.5 to 10.4) | 23.9 (19.7 to 30.5) |
| First receipt | 8.5 (7.1 to 11.9) | 38.4 (34.1 to 45.1) |
| Both receipts | 12.4 (10.9 to 15.7) | 57.8 (53.2 to 64.3) |
| Opener, send to receipt | 3.2 (3.0 to 3.4) | 19.0 (18.8 to 19.4) |
| Other phone, send to receipt | 5.3 (5.3 to 5.5) | 33.4 (33.1 to 33.6) |
| First connection request to both receipts | 9.2 (9.2 to 9.3) | 47.9 (47.6 to 48.1) |
| Sounds in that time | 6 | 10 |

**The order was not cleanly alternated.** It should have been K-1, W-1, K-2, W-2 and so on. A mistake
in the script passed K-1's and K-2's options as one word, and both stopped with a usage error before
any sound was made. They are not counted as attempts. W-1 and W-2 therefore ran first. K-1 and K-2 were
then run, followed by K-3, W-3, K-4, W-4 and so on. **All 12 attempts began with the Mac above its load
limit**, at loads of 33 to 177.

### Was every sound readable by the other phone?

Decoded from the recordings afterwards, both phones' microphones:

| | Played and complete | Readable in both recordings |
|---|---:|---:|
| K, short sounds | 79 | 79 |
| W, default settings | 117 | 117 |

In each W attempt one more sound was cut off when the app stopped at the end. Those six are not in the
table. While running, the phones' own counters showed 78 of the 79 short sounds on the Pixel and 75 on
the Moto. Why five are missing there is not known. No text or receipt had to be sent again.

### Signal

| At the listening phone, median (range) | Full volume, B | Half volume, K |
|---|---:|---:|
| Pixel's sounds at the Moto, power over noise (dB) | 50 (49 to 50) | 36 (36 to 36) |
| Moto's sounds at the Pixel, power over noise (dB) | 55 (54 to 56) | 35 (33 to 37) |
| Pixel's sounds, as the decoder saw them (dB) | 16 (16 to 16) | 18 (17 to 18) |
| Moto's sounds, as the decoder saw them (dB) | 16 (16 to 17) | 17 (15 to 18) |

Power over noise is 2 to 10 kHz, half a second of each sound against the quiet before the start. The
second pair is the signal-to-noise ratio that the decoder estimates from the frame itself, which also
counts echoes and distortion as noise. It did not fall when the volume did, although the sound came in
14 to 20 dB weaker. So background noise does not seem to be what limits these phones in this room.
That is an inference from two volumes, not a test of the cause. For W, power over noise was 32 dB (32 to
33) for the Pixel's sounds and 29 dB (29 to 33) for the Moto's.

| Attempt | Began | First phone | Start difference (s) | Opener | Result | Mac load | Connected (s) | First receipt (s) | Both receipts (s) | Opener: send to receipt (s) | Other: send to receipt (s) | Both sounding at once | Archive |
|---|---|---|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| W-1 | 13:09 | Pixel | 2.8 | Moto | pass | 33* | 20.9 | 35.7 | 54.9 | 19.2 | 33.6 | 0 | `W-1-20261224-130902` |
| W-2 | 13:14 | Moto | 4.5 | Pixel | pass | 44* | 23.2 | 37.8 | 57.1 | 19.4 | 33.4 | 0 | `W-2-20261224-131425` |
| K-1 | 13:19 | Pixel | 2.8 | Pixel | pass | 38* | 6.1 | 7.4 | 11.4 | 3.2 | 5.3 | 0 | `K-1-20261224-131942` |
| K-2 | 13:24 | Moto | 4.7 | Moto | pass | 61* | 5.5 | 7.1 | 10.9 | 3.2 | 5.3 | 0 | `K-2-20261224-132451` |
| K-3 | 13:30 | Pixel | 9.4 | Pixel | pass | 54* | 8.0 | 9.3 | 13.6 | 3.0 | 5.5 | 0 | `K-3-20261224-133010` |
| W-3 | 13:35 | Pixel | 9.2 | Pixel | pass | 37* | 24.7 | 39.1 | 58.4 | 18.8 | 33.1 | 0 | `W-3-20261224-133537` |
| K-4 | 13:40 | Pixel | 10.3 | Pixel | pass | 144* | 10.4 | 11.9 | 15.7 | 3.2 | 5.3 | 0 | `K-4-20261224-134056` |
| W-4 | 13:46 | Pixel | 10.1 | Pixel | pass | 143* | 27.6 | 42.0 | 61.5 | 18.8 | 33.4 | 0 | `W-4-20261224-134628` |
| K-5 | 13:51 | Moto | 8.3 | Pixel | pass | 142* | 6.6 | 8.1 | 12.0 | 3.4 | 5.3 | 0 | `K-5-20261224-135144` |
| W-5 | 13:56 | Moto | 8.4 | Moto | pass | 177* | 30.5 | 45.1 | 64.3 | 18.9 | 33.4 | 0 | `W-5-20261224-135659` |
| K-6 | 14:02 | Moto | 2.0 | Pixel | pass | 69* | 7.4 | 8.8 | 12.8 | 3.1 | 5.4 | 0 | `K-6-20261224-140227` |
| W-6 | 14:07 | Moto | 1.9 | Moto | pass | 50* | 19.7 | 34.1 | 53.2 | 19.0 | 33.4 | 0 | `W-6-20261224-140741` |

## How soon does the other phone answer?

This is the silence between the end of one phone's sound and the start of the other's answer. It is
measured in the recordings of B-1 to B-6, HB-1 to HB-3 and K-1 to K-6. A device that wants to try again
sooner has to wait at least this long, or it talks over the answer.

| Sound that was answered | Answers | Median (s) | 95th percentile (s) | Longest (s) |
|---|---:|---:|---:|---:|
| Hands over the turn, and carries a text | 33 | 0.62 | 0.70 | 0.72 |
| Hands over the turn, without a text | 54 | 0.59 | 0.83 | 0.96 |
| Carries a text, does not hand over the turn | 33 | 0.57 | 0.91 | 0.96 |

**120 answers, the longest after 0.96 s.** These are two phones only. A device whose audio system
takes longer to start playing would answer later.

## The text that waited: S-7

In S-7 the opener's text was confirmed after 7.4 seconds, where the other six S starts took 3.8 to 4.0.
Its sound went out about 3.5 seconds late. Nothing was lost and nothing was repeated.

**What happened.** The Moto asked to connect. Its long-sound detector took the end of that request for
the start of a four-second data frame. The Pixel accepted, and the Moto had a text to send. But it held
back until the data frame, which did not exist, would have ended.

**Replay.** The Moto's recording was fed through the library again, with the same random seed and start
time. This covers the Moto's side only, and the Pixel's sounds stay where they were in the recording.

| Library | Connected (s) | Text goes out (s) |
|---|---:|---:|
| `923f7aa1` (S), `793ede91` (B) and `main` at `7c6f2c4b` | 4.18 | 8.03 |
| The fix, first version (`b236bb98`) | 4.18 | 4.56 |
| The fix as proposed in PR #319 (`47b12484`) | 4.18 | 4.56 |

Times here count from the start of the Moto's own link. 33 attempts, 66 recordings (T, S, B, H, HB and
those half-volume runs that had finished), were then replayed with `main` at `7c6f2c4b` and the first
version of the fix. Each read as many control sounds with the fix as without, and 45 were identical in every respect. S-7
is the only one in which the time of connecting or of the first text changed. In 19 of the other 20 the
only difference is that the phone speaks sooner after a later silence. In the last, the Moto's in T-8,
one long sound that `main` found and ignored is no longer found; that replay did not follow the real
attempt closely enough to connect. PR #319 itself was replayed only on S-7 for this page.

## The same day, before these series

Three smaller sets ran on the same phones, at full volume, with one short text each way after 60
seconds of silence. They used earlier builds and other start rules, so do not put their times beside the
tables above.

| Began | What | Build | Passed in 90 s | Both receipts, median (range) |
|---|---|---|---:|---:|
| 05:45 | Defaults, listening for both data formats | `e9dc797` (PR #277) | 7 of 8 | 74.5 s (71.5 to 141.5) |
| 06:36 | Compact control frame, before short texts existed | `c0e5738` (PR #272) | 5 of 5 | 33.9 s (31.4 to 68.6) |
| 06:41 | Whole control frames, alternating with the row above | `c0e5738` (PR #272) | 3 of 5 | 75.4 s (71.3 to 108.5) |
| 07:59 | Whole control frames, shorter playback queue | `a93f130e` (PR #289) | 3 of 3 | 73.4 s (72.2 to 76.3) |

The three failures were all late: both texts arrived, and the last receipt came after 141.5, 108.5 and
94.9 seconds. In the last three rows both phones were set by hand to listen for profile 14. One attempt
of each kind on an earlier build of PR #272 (`4776932`) passed in 34.0 and 81.9 seconds and is not
counted, because the receiver was changed after them. Eight launches at 03:52 stopped before any sound
because the script could not find `adb`.

## Limits

- **One room, one placement, two phones, one day.** Nobody was working in the garage, as far as is known.
- **Still phones.** Nothing here says what a hand, a pocket or walking does.
- **Series 1 and 2 are not interleaved with each other**, nor are the full-volume and half-volume
  attempts. Within a series the kinds alternate, except where said above.
- **Few attempts.** The ranges are what was seen, not bounds.
- **Half volume was still a strong signal.** Where the short sounds or the defaults give up was not
  reached, so this does not say which of them holds out longer.
- **The clocks** of the phones are matched to the Mac's through `adb`, good to a few hundredths of a
  second. Times from one phone's own log do not depend on that.

## Where the evidence is

The recordings, logs, plans, rules and analysis scripts are kept outside the repository, on the bench
Mac, under `~/dev/cyrinx-artifacts/garage/`. The columns above headed "Archive" name one directory per
attempt.

| Series | Directory |
|---|---|
| 1, H-1, H-2 | `burst-20261224` |
| 2, 3, HB-1 to HB-3, S-7 replay | `open-floor-20261224` |
| Before these series | `coldstart-both-formats-20261224`, `compact-control-20261224` |

In each, `PROTOCOL.md` holds the rules with the time of every change to them. `summary.py`,
`held_times.py`, `weak_summary.py` and `gaps.py` print the numbers used here.

# Quick turns between two still phones, 2026-12-25

## In plain English

Two phones hold a conversation by sound. How long after someone presses send does the message count as
confirmed? This trial measured it with a Pixel 7a and a Moto G, both lying still in one garage, after a
series of changes that make the phones answer sooner and send at once.

**Every one of the 176 messages was confirmed, none sent twice**, in 20 attempts that each began with both
apps starting from nothing. 40 of the messages were the two short texts that open each attempt.

| Sent while the channel was free | Messages | Confirmed after, median (range) |
|---|---:|---:|
| 40 bytes, phone that opened the connection | 18 | 3.0 s (2.9 to 3.0) |
| 40 bytes, the other phone | 18 | 2.6 s (2.6 to 2.7) |
| 40 bytes right after a receipt, either phone | 32 | 3.1 s (2.9 to 4.5) |
| 300 or 700 bytes, phone that opened the connection | 8 | 4.9 s (4.8 to 5.1) |
| 300 or 700 bytes, the other phone | 8 | 7.3 s (7.1 to 7.4) |
| 5,000 bytes, phone that opened the connection | 4 | 12.1 s (12.1 to 12.7) |
| 5,000 bytes, the other phone | 4 | 14.5 s (14.5 to 14.6) |

On a free channel the message itself arrived 1.1 to 2.9 seconds before the sender heard that it did.

**A later build removed most of the difference between the two phones** (PR #350). Until then the phone that
had not opened the connection first asked for a turn before a longer message; now it sends at once when the
channel is quiet.

| Sent while the channel was free | Before (`7c51bb8c`) | With PR #350 (`77296a0f`) |
|---|---:|---:|
| 700 bytes, the other phone | 7.3 s (7.1 to 7.4), 4 messages | **4.0 s** (4.0 to 5.5), 8 messages |
| 5,000 bytes, the other phone | 14.5 s (14.5 to 14.6), 4 | **11.3 s** (11.2 to 12.4), 4 |
| 700 bytes, phone that opened the connection | 4.8 s (4.8 to 5.0), 3 | 4.9 s (4.9 to 4.9), 4 |
| 40 bytes, phone that opened the connection | 3.0 s, 18 | 3.0 s, 6 |
| 40 bytes, the other phone | 2.6 s, 18 | 2.6 s, 6 |

**When both phones send at once it takes longer**: with 300 or 700 bytes and another message under way, 16
messages took 4.7 to 10.6 seconds. This was measured before PR #350 only.

**From a cold start** to a confirmed text each way took 10.5 seconds in the middle of six attempts (8.8 to
12.7), counted from when the second app started.

**What this does not show:** any other room, any other distance, a phone that moves or is held, an iPhone, a
Mac, or a noisy place. Most rows hold 4 to 8 messages, so a failure that happens once in twenty would
probably not have been seen, and the two builds ran one after the other, not in turns.

## What held things up

- **Echoes taken for new sounds.** In 2 of the 6 cold starts the echo of a greeting looked like the start of a
  long sound, and the phone kept quiet for its 4.2 seconds: about 2 seconds lost. In 4 of the 12 longer
  messages from the second phone with PR #350, something in or right after the message itself looked like the
  start of another sound, and the receipt waited 1.1 to 1.5 seconds. Replaying the recordings through the same
  code showed the wait in one of the two starts and in all four messages.
- **Working out a long sound.** The phone inserts 15 to 40 ms of silence before a full long sound while it is
  still being encoded. No recording had a gap inside one.
- One block of one long sound was damaged, in the last attempt. The message was confirmed without a repeat.

## How it was done

The plan was written before the first attempt. Placement, volume (full on both) and phones were those of the
[study of the day before](garage-short-sounds-2026-12-24.md). Both phones sent and listened for one data format,
set by hand (profile 14); by default they listen for two. The times come from both phones' logs and recordings, on one clock.

The builds were `feature/short-bulk` at `7c51bb8c` (parts 1 to 5) and `feature/open-floor-long-2` at `77296a0f`
(part 6), each merged locally with a test command that sends messages at set times. The first is an
earlier state of PR #344, whose later changes concern lost sounds; the second is PR #350.

The [data folder](results/garage-quick-turns-2026-12-25/README.txt) has the plan, one row per message and per
attempt, and the summary. The recordings (2.1 GB) are kept outside the repository.

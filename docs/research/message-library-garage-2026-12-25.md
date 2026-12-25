# The message library with real sound, two phones in a garage, 2026-12-25

**In plain English:** a small app that uses only the message library, `SoundMessenger`, ran on two Android phones
that lay in a garage. In all 14 runs the phones found each other and every message arrived once, unchanged and
confirmed. A short text took about 3 seconds. A message of 5,000 bytes took 8 seconds from one phone and 13 to 27
from the other, and the slowest of these show a fault that is being looked into.

It was the library's first run with real sound. It says nothing about other phones, other rooms, noise or phones in the
hand.

## How it was done

- A Pixel 7a and a Moto G, at full media volume. The distance and the noise were not recorded. Commit 8bcfa445.
- The app was made outside this repository from [Add Cyrinx to your app](../ADD_TO_YOUR_APP.md), with the guide's code
  for Android copied unchanged. The first build succeeded. A second screen, added for the measurement, sent messages of
  given lengths and wrote down every event.
- The rules were fixed before the first sound. Every run counts, none was repeated, and both apps were started fresh each
  time, the second 3 seconds after the first.

## Swapping cards with the guide's own screen

Both phones send a card of a few dozen bytes as soon as they are connected. A run is good if both cards arrive and are
confirmed within 120 seconds of the second tap. All 6 were. Seconds after the second tap until the card arrived, and
until the phone's own card was confirmed:

| Run | Pixel: arrived / confirmed | Moto: arrived / confirmed |
|---:|---:|---:|
| 1 | 11.7 / 14.8 | 13.5 / 13.5 |
| 2 | 6.7 / 6.7 | 5.0 / 8.1 |
| 3 | 15.3 / 15.3 | 13.5 / 16.7 |
| 4 | 10.0 / 13.1 | 11.8 / 11.8 |
| 5 | 6.8 / 10.0 | 8.6 / 8.6 |
| 6 | 7.9 / 11.0 | 9.6 / 9.6 |

Both cards were confirmed after 8.1 to 16.7 seconds (median 12).

## Messages of random bytes

One phone sent and the other listened. Each message went 3 seconds after the one before was confirmed. A run is good if
all were reported delivered and arrived once each with the same SHA-256, and nothing else arrived. All 8 were.
Seconds from sending to confirmed, on the sender's clock:

| Run | Sender | Connected first | 40 bytes | 700 bytes | 5,000 bytes | 20,000 bytes |
|---:|---|---|---:|---:|---:|---:|
| 7 | Pixel | Moto | 2.7 | 4.0 | 26.9 | |
| 8 | Moto | Moto | 3.0 | 4.9 | 7.9 | |
| 9 | Pixel | Pixel | 3.0 | 4.9 | 13.1 | |
| 10 | Moto | Moto | 3.0 | 4.8 | 7.9 | |
| 11 | Pixel | Moto | 2.6 | 4.0 | 26.5 | |
| 12 | Moto | Moto | 2.9 | 4.8 | 8.0 | |
| 13 | Pixel | Moto | | | | 47.3 |
| 14 | Moto | Pixel | | | | 11.7 |

- **A fault:** when the Pixel sent 5,000 bytes and the Moto had connected first, it took twice as long. The sample chat
  app showed the same with an older commit that day ([its runs](../../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)): the
  first long sound did not come, and the message was announced a second time. The library keeps no record of
  its sounds, so that this is the same fault is an inference.
- The Moto is faster with long messages. Since pull request 370 some phones use denser sounds; that this is
  the reason was not checked.
- After the sender called `stop()`, the other phone reported the end of the connection 1.1 seconds later, in 8 of 8 runs, and
  `stop()` returned after 1.0 to 1.1 seconds on the sender and 0.1 to 0.2 on the listener.

## What this does not show

Fourteen runs in one place can't show a failure that happens once in twenty. Nothing was tried with a Mac, an
iPhone, a third device in the room, music, or phones that move.

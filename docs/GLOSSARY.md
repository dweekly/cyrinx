# Glossary

## In plain English

The documents in this repository were written over many months and use a lot of shorthand. This page
explains it: words about sending data by sound, words about how results are judged, the numbered
signal settings, and the labels that come from the project's plans. You can look things up here as you
need them; nothing else depends on reading it first.

## Sending data as sound

| Term | Meaning here |
|---|---|
| Acoustic modem | Software that turns bytes into sound and sound back into bytes |
| Frame | One complete burst of sound carrying a fixed amount of data. The numbered profiles below last up to about 4.5 seconds |
| Block | 256 bytes of data inside a frame, with its own checksum. A damaged frame can still deliver its good blocks |
| Checksum, CRC | A short number computed from data. If it does not match on arrival, the data is damaged |
| Preamble, chirp | A sweep at the start of a sound that lets the receiver find where it begins. It rises in the frames that carry data and falls in the short control sound |
| Tone, subcarrier, bin | One of the many narrow slices of pitch that carry data side by side |
| OFDM | Sending on hundreds of closely spaced tones at once. The method behind every fast Cyrinx format, and also behind Wi-Fi |
| Symbol | One short step of the signal. A frame is a row of symbols |
| Guard interval, cyclic prefix, CP | Extra sound at the start of each symbol that lets echoes of the previous one die away. Longer guards survive more echo and cost speed |
| Pilot | A tone carrying a known pattern, so that the receiver can measure what the room did |
| QPSK, 16-QAM, 64-QAM | How many bits each tone carries per symbol: 2, 4 or 6. More bits are faster and more fragile |
| FEC, code rate, Viterbi | Forward error correction: spare information sent so that errors can be repaired. "Rate 3/4" means three useful bits in every four sent. Viterbi is the repair method |
| LLR | Log-likelihood ratio: how sure the receiver is about a bit, which helps the repair |
| EVM | Error vector magnitude: how far received tones land from where they should. Lower is cleaner |
| MRC, diversity | Combining two microphones by trusting the better one more at each pitch. "Diversity" is having more than one to choose from |
| Clock offset, ppm | Two devices' audio clocks never run at exactly the same speed. The difference is given in parts per million |
| Clock-corrected receiver | The receiver that measures that difference and removes it before decoding |
| Impulse response, delay spread | What a single click would sound like after the room's echoes, and how long those echoes last |
| Downlink, uplink | Usually laptop to phone, and phone to laptop |
| MFSK | A slow signal that carries data by which few tones it plays, out of a larger set. It does not need a precise measurement of the room, but it is not always the more reliable choice: none of the 20 desk attempts that used it for greetings and receipts finished in time, with the Mac under heavy load |
| D-CSS | The chirp-based signal used by the original protocol |
| Scrambler | Mixes data with a fixed random-looking pattern before sending. Without it, a frame of mostly zeros can lose some or all of its blocks. It is not encryption |
| Bearer | The kind of signal used to carry a message. The control bearer carries short messages such as greetings and receipts |
| Control sound, compact control frame | The sound that carries greetings, turns and receipts. The compact one, 0.6 to 1.2 seconds long, has been the default since 2026-12-24, and also carries messages of up to 238 bytes. The chat apps add 34 bytes of their own, so their texts fit up to 204 bytes. Before that each was a whole frame of about 4 seconds. Two devices must use the same kind |
| Beacon | A short "I am here" message that lets devices find each other |

## Talking and delivery

| Term | Meaning here |
|---|---|
| `SoundMessenger` | The library that an app calls to send messages on a Mac or on Android ([MESSAGING.md](MESSAGING.md)). It uses the live link |
| Live link | The code that joins listening, sending and the conversation rules so that two devices can exchange messages ([LIVE_LINK.md](LIVE_LINK.md)) |
| Session engine | The conversation rules: who speaks when, what was received, what to send again ([SESSION_ENGINE.md](SESSION_ENGINE.md)) |
| Half duplex, turn | The devices are meant to take turns making sound. A turn is one device's time to speak |
| Receipt | The other device confirming that it holds the whole message |
| Reliable, best effort | Send lost pieces again, within set limits, and report whether delivery was confirmed; or send once and hope |
| ARQ, selective repeat | Sending again only the pieces that were lost |
| Batch, streaming | Decoding a finished recording, or decoding while the microphone runs |

## How results are judged

| Term | Meaning here |
|---|---|
| kbps | Thousand bits per second. 8 kbps is one kilobyte a second |
| Goodput | Correct data delivered, divided by a stated length of time. Each result must say which time it counts |
| Over the air, OTA | Real sound between a real speaker and microphone |
| Digital loopback | The sound samples are handed straight to the decoder. No speaker, room or microphone |
| Replay | Decoding a saved recording again |
| Null sink, file-fed | Tests with a real phone but no sound: output is thrown away, or input comes from a file |
| Bench, desk, garage | The one place where the real-sound tests happen. It is a single room |
| Expected-set check, strict ordered check | Two ways to count a correct block: it is one of those sent, or it is the right one in the right place. The second is stricter |
| Gate | A pass mark written down in advance. "Merge gate" and "promotion gate" are the marks for adding code and for recommending it |
| Preregistered | The method and pass mark were written before the data was collected |
| Spike | A small experiment to answer one question, not meant to ship |
| Golden vector, fixture | Saved input with a known right answer, used by tests |
| HIL | Hardware in the loop: testing with real devices |

## The numbered profiles

A **profile** is one complete signal setting. Both devices must use the same one for a transmission.
The last column is **calculated** from each frame's size and length, with no losses. Losses, pauses
and replies reduce it.

| Profile | Meant for | Bits per tone | Guard | Data per frame | Calculated top rate |
|---:|---|---:|---:|---:|---:|
| 1 | Touching; the cautious original setting | 4 | 16 ms | 19,200 bytes | 38.4 kbps |
| 2 | Touching; Moto G | 4 | 5 ms | 19,200 bytes | 46.9 kbps |
| 3 | Touching; Pixel 7a. Measured 65.9 kbps with pauses | 6 | 2 ms | 27,392 bytes | 71.2 kbps |
| 4 | Touching; Pixel 7a. Measured 69.7 kbps without pauses, losing more blocks | 6 | 2 ms | 43,264 bytes | 76.8 kbps |
| 5 | Touching; experiment with less error correction | 6 | 2 ms | 34,304 bytes | 89.2 kbps |
| 6 to 10 | Profiles 1 to 5 with the scrambler on | as above | as above | as above | as above |
| 11 | Apart on a desk | 2 | 85 ms | 5,376 bytes | 10.8 kbps |
| 12 | Apart on a desk; what a Mac sends by default | 4 | 85 ms | 10,752 bytes | 21.7 kbps |
| 13 | Apart on a desk, more echo | 4 | 171 ms | 8,192 bytes | 15.5 kbps |
| 14 | Apart on a desk; what a phone sends by default | 2 | 171 ms | 2,816 bytes | 5.3 kbps |
| 15 | Apart on a desk, for a phone sending | 4 | 171 ms | 5,888 bytes | 11.2 kbps |
| 16 | Apart on a desk, over a good path; what a phone sends for long messages while it hears another phone clearly | 4 | 85 ms | 12,032 bytes | 21.5 kbps |
| 17 | Apart on a desk, short, for messages of a few sentences; experimental | 2 | 85 ms | 768 bytes | 4.4 kbps |
| 18 | Apart on a desk, over a good path, short; experimental, not used by default | 4 | 85 ms | 3,072 bytes | 14.8 kbps |

"By default" means for data sent by `SoundMessenger`, the chat apps and the live-link tools, which listen for both 12 and 14. Greetings, receipts and messages of up to 238 bytes use the control sound instead.
The live link keeps 8 bytes of every 256 for itself, so a message gets a little less than the data per frame shown. The C library makes the caller choose.
Exact values are in [cyrinx_profiles_v2.json](../Tests/Fixtures/profiles/cyrinx_profiles_v2.json).

## Labels from the project's plans

| Label | Where it comes from |
|---|---|
| C3-01 to C3-35 | Numbered steps of the [3.0 plan](CYRINX_3_PLAN.md) |
| Rank 1 to Rank 15 | Order of importance in the [roadmap](../ROADMAP.md) |
| ADR 0001 to 0006 | Architecture decision records: why the code is built the way it is ([list](adr/README.md)) |
| Entry 26, entry 28 and so on | Numbered items in [what failed and why](NEGATIVE_FINDINGS.md) |
| Experimental, qualified, compatibility | How much evidence a profile has. "Qualified" means tested on the one route named, not on devices in general |
| Launch push | One working session on 2026-11-30 and 2026-12-01, [recorded here](LAUNCH_PUSH_2026-11-30.md) |
| #123 | A GitHub issue or pull request in this repository |

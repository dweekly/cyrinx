# Two devices of the same kind cannot connect: a common default profile (2026-12-24)

Status: proposal for issue #230. No code has changed. The owner decides.

## In plain English

Each device in a live link sends in one sound format (a "profile") and listens for one. A Mac
sends profile 12 and listens for 14. A phone does the opposite. That works for a Mac with a
phone. It cannot work for two phones or two Macs, because each listens for a format the other
never sends.

**Recommendation: make every app and tool send and listen for profile 14 by default, as an
interim default for an experimental link.** It needs no change to the wire format or the public
API. The cost is that a Mac sending a long transfer to a phone carries about a quarter as much
per second as now. A chat message fits in one frame of either profile, so it costs little more.

This fixes a configuration mistake. It does not show that profile 14 is robust. Every
measurement below comes from one desk, and nothing has been measured while moving.

## What happens today

| Endpoint | Sends | Listens for | Where it is set |
|---|---|---|---|
| Mac chat, `cyrinx-air-link` | 12 | 14 | `MacLiveLink.swift`, `AirLink.swift` |
| Android chat | 14 | 12 | `LiveLinkPort.kt` |
| Android and iOS test apps, `link` command | 14 | 12 | `LinkCommands.kt`, `LinkCommands.swift` (iOS: #250) |
| Bench script | passes the pair above | | `scratch/garage/link_smoke.py` |
| C library | none | none | `cyrinx_link_config_init` leaves both 0; the caller must choose |

| | Profile 12 | Profile 14 |
|---|---|---|
| Band | 300 to 23,000 Hz | 300 to 17,000 Hz |
| Modulation | 16-QAM, rate 1/2 | QPSK, rate 1/2 |
| Guard for echoes | 85.3 ms | 170.7 ms |
| One frame | 3.97 s, 10,752 bytes | 4.22 s, 2,816 bytes |

Beacons, grants and receipts on the default bearer are also whole frames of the sending profile.
All these profiles start with the same chirp, so a listener on the wrong profile can notice a
frame, but it cannot read it, not even to learn who sent it.

Two default phones and two default Macs were not tested directly. The failure follows from the
settings, and a run with a mismatched pair failed as expected.

## What the measurements say

The source is the cold-start and device-pair study of 2026-12-02 (PR #229,
`docs/research/cold-start-matrix-2026-12-02.md` on `research/cold-start-matrix`): one desk, one
evening, a Mac, a Pixel and a Moto, with heavy and mostly unrecorded load on the Mac.

Blocks recovered between devices, one frame per cell except profile 14 (two frames, same
result). Where a phone listens, both its microphones are used:

| From, to | 11 | 12 | 13 | **14** | 15 |
|---|---:|---:|---:|---:|---:|
| Mac to Pixel | 21/21 | 42/42 | 32/32 | **11/11** | 23/23 |
| Mac to Moto | 21/21 | 42/42 | 32/32 | **11/11** | 23/23 |
| Pixel to Mac | 0/21 | 0/42 | 0/32 | **11/11** | 19/23 |
| Pixel to Moto | 3/21 | 16/42 | 0/32 | **11/11** | 23/23 |
| Moto to Mac | 20/21 | 12/42 | 0/32 | **11/11** | 23/23 |
| Moto to Pixel | 21/21 | 42/42 | 32/32 | **11/11** | 23/23 |

- **14 is the only profile that recovered every block on all six paths.** 15 has the same band
  and guard and carries twice as much. It came close: 19 of 23 on one path.
- Profiles 1 to 10 cannot be used on the live link; their frames exceed its 64-block limit.
- **Two phones both on 14 delivered both messages in all 10 cold starts.** 8 met the 90 s limit;
  the other two finished at 90.8 and 91.6 s.
- **14 does fail.** With the Pixel and the Mac both turned down, the pair missed the limit in 4
  of 5 attempts. The Pixel already sends 14 to the Mac today, so this proposal neither causes
  nor fixes that. The one pass had a Mac microphone about 14 dB quieter than the others.

**Not measured:** a live link with the Mac sending 14, two Macs, any iPhone, a second room, and
any moving device.

### Movement is the main unknown

All five usable profiles have the same 5.9 Hz spacing between tones and frames of about 4 s. At
17 kHz, walking the phone at 0.1 m/s shifts the pitch by about 5 Hz, or 290 parts per million.
The receiver estimates one steady clock error, searching 150 parts per million either way in each
of two passes, and learns the room once at the start of the frame. A phone moved during a 4 s
frame may therefore be lost, whichever of these profiles is used. A longer echo guard does not
help. This is reasoning from the receiver's design; no test has measured it.

If movement matters for 3.0, the answer is a different frame design, not a different choice among
these five.

### Would two devices on one profile hear themselves?

Yes, physically: both phones decoded their own profile 14 frames. The link already discards what
overlaps its own transmissions with a 200 ms margin, and recognizes its own late beacons by
identity. Tests cover both cases with profile 12 at both ends. What is not measured is how often
that rule also discards a real reply that overlaps, on 14 at both ends.

## Options

| | Wire format | Public API | Fixes same-kind pairs | Main drawback |
|---|---|---|---|---|
| **A. 14 and 14 everywhere** | none | none | yes | Mac to phone frames carry 667 payload bytes per second against 2,710 |
| **B. Set by role** | none | none if set by hand | only when a person sets both ends correctly | the link elects roles only after discovery, which is what fails |
| **C. Listen for both** | none | none if the set is fixed inside the library | not by itself | a phone still sends 14 and a Mac 12, and both directions must work: Pixel to Moto on 12 lost blocks. More decoding |
| **D. Choose from the peer's capability** | new messages | a way to state and report profiles | only on top of a format both ends hear first | most work; both ends must switch together and recover when one misses it |
| **E. 14 for discovery and control, a faster profile for messages, set by hand** | none known; to be checked | separate control and message profiles | yes, while the message profile is 14 or works both ways | needs C's second receiver |
| **F. Alternate profiles until a peer is heard** | none | none | perhaps | slower discovery, which already takes up to 31 s and causes the missed limits |

**Why D cannot stand alone.** The beacon's capability field is a checksum of the wire version and
security mechanism, so it names no profile. The beacon also travels in the sending profile: a
device must hear its peer before it can read what the peer supports. A supplies that common start.
A separate control format could too: MFSK passed none of 20 attempts on this desk, under load; the
compact frame delivered 116 of 116 in offline decoding, also under load, and is not in the C
library (#241, #256).

**D is already in the 3.0 plan.** `docs/CYRINX_3_PLAN.md` lists "negotiate and activate a
qualified bulk profile" in the release definition, with recovery when one end misses the switch
(C3-21). A does not replace that work. It is the common start that work needs.

## Recommendation

1. **Now: A**, in both chat apps, `cyrinx-air-link`, both test apps and the bench script, in one
   change. Leave the C library without a default, so its callers still choose. Tools keep their
   explicit profile options, so 12 from Mac to phone remains available there.
2. **Keep D where the 3.0 plan has it.** Moving it out of 3.0 is a separate decision for the
   owner.
3. **Do not call 14 the shipping default** until it has passed in simulated rooms with echo, noise
   and movement, and in at least one more real room. Compare it there with 15, which carries twice
   as much, using pass marks written down first.

**Consequence to accept:** a device with the new defaults and one with the old cannot talk, in
either pairing, unless the profiles are set by hand. Both ends need the update.

## How to check the change

The current tests would not catch this mistake. The command-line dry run and both apps'
self-tests build the second device by swapping the first one's profiles, so a bad default pair
always looks complementary.

- Build both endpoints from the settings the apps really ship, never by swapping, and run every
  pairing: Mac and Mac, Mac and phone, phone and phone. With today's settings the same-kind pairs
  must fail. Checking only that each device sends what it hears is not enough: Macs on 12 and
  phones on 14 would pass that.
- Require exact bytes both ways, each message delivered once, a confirmed receipt and a time limit,
  over many random seeds.
- Repeat the self-hearing tests on 14, with a late echo, with both ends starting together, and
  with a real reply near the discard margin.
- Movement needs a simulation that changes the sound itself during a frame. The existing "moving
  phone" simulation only generates packet statistics, and the virtual channel only a steady clock
  error.
- On the air, when someone can be at the bench: the Mac with each phone on 14 both ways, at both
  volumes, and one iPhone.

## Not part of this proposal

An exchange takes 60 to 90 s mostly because about eleven control messages each fill a 4 s frame.
A adds about a quarter of a second to each frame the Mac sends and does not otherwise change that.
The compact control frame is the candidate for it (#256).

## Review

An independent review checked this proposal against the sources on 2026-12-24. It led to the
comparison with profile 15, options E and F, the section on movement, the correction about the 3.0
plan, and the stricter checks. One of its points was declined: the Mac recovered none of its own
14 frames in the pair study, but the study traces that to the Mac's input losing the first frame
as a capture opens, not to the profile.

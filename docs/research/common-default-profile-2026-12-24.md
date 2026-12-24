# Two devices of the same kind cannot connect: a common default profile (2026-12-24)

Status: proposal for issue #230. No code has changed. The owner decides.

## In plain English

Each device in a live link sends in one sound format (a "profile") and listens for one. A Mac
sends profile 12 and listens for 14. A phone does the opposite. That works for a Mac with a
phone. It cannot work for two phones or two Macs, because each listens for a format the other
never sends.

**Recommendation: every device listens for both formats and keeps sending what it sends today.**
Two phones then meet on profile 14, which worked both ways between the two phones measured. Nothing
that works today gets slower, and the wire format does not change. It does need a second bulk
receiver in the C link and a way to configure it, and up to twice the decoding work, not yet
measured on a phone. Two Macs would use profile 12 with each other, which nobody has tested.

**Correction, 2026-12-24.** The first version of this proposal recommended profile 14 everywhere,
which cuts what a Mac can send a phone to about a quarter per second. It dismissed listening for
both because Pixel to Moto on 12 lost blocks. That reason was wrong: phones would still send 14.

This fixes a configuration mistake. It does not show that profile 14 is robust. Every
measurement below comes from one desk, and nothing has been measured while moving. In simulation, a
strong moving echo loses frames on every desk profile tested, 14 included.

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

No recording of a moving device exists. A simulation on 2026-12-24 (PR #264,
`docs/research/moving-echoes-2026-12-24.md` on `claude/project-thread-qjgl8a`) says where the risk
lies. **These results are simulated**; that study treats a failure as a lead to check on hardware,
and a pass as no proof for a real room.

- **A strong echo that changes length loses frames on every desk profile it tested, 14
  included.** With one echo lengthening at 3 mm/s or more, 14 kept 9 or 10 frames of 15, and lost
  them once the echo was 0.6 times as strong as the direct sound. The same echoes standing still
  cost nothing.
- **14 did no worse than the others tested** (11, 12 and 13). At 3 mm/s, 12 and 13 kept 6 of 15.
  Profile 15 was not tested.
- **A shift of all the sound together is easier.** The desk profiles decoded at 10 cm/s and failed
  at 30 cm/s, a slow walk.

The study's likely explanation, which it did not isolate, is that the receiver learns the room once
and holds that for the whole frame of about 4 s. A longer echo guard would not help with that.
Whether a phone moved by hand produces echoes this strong is not known; recording one is the next
check.

If it does, the answer for 3.0 is shorter frames or a receiver that follows the room during a
frame, not a different choice among these five profiles.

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
| **C. Listen for both, send as today** | none | a second receive profile, or a fixed set inside the library | yes for phones, on 14; two Macs would use 12, untested | a second receiver on every device: up to twice the decoding, unmeasured on a phone |
| **D. Choose from the peer's capability** | new messages | a way to state and report profiles | only on top of a format both ends hear first | most work; both ends must switch together and recover when one misses it |
| **E. 14 for discovery and control, a faster profile for messages, set by hand** | none known; to be checked | separate control and message profiles | yes, while the message profile is 14 or works both ways | needs C's second receiver |
| **F. Alternate profiles until a peer is heard** | none | none | perhaps | slower discovery, which already takes up to 31 s and causes the missed limits |

**Why D cannot stand alone.** The beacon's capability field is a checksum of the wire version and
security mechanism, so it names no profile. The beacon also travels in the sending profile: a
device must hear its peer before it can read what the peer supports. A or C supplies that common start.
A separate control format could too: MFSK passed none of 20 attempts on this desk, under load; the
compact frame delivered 116 of 116 in offline decoding, also under load, and is not in the C
library (#241, #256).

**D is already in the 3.0 plan.** `docs/CYRINX_3_PLAN.md` lists "negotiate and activate a
qualified bulk profile" in the release definition, with recovery when one end misses the switch
(C3-21). C does not replace that work. It gives same-kind pairs the common start that work needs.

## Recommendation

1. **Now: C.** Add a second bulk receiver to the C link, and have both chat apps, `cyrinx-air-link`,
   both test apps and the bench script listen for 12 and 14. Macs keep sending 12 and phones 14.
   All these profiles share a chirp, so both receivers find every frame and one fails to decode it:
   the link must not count that failure as a damaged frame. A stays the fallback if the second
   receiver costs too much on a phone.
2. **Keep D where the 3.0 plan has it.** Moving it out of 3.0 is a separate decision for the
   owner.
3. **Do not call 14 the shipping default** until it has passed in simulated rooms with echo, noise
   and movement, and in at least one more real room. Compare it there with 15, which carries twice
   as much, using pass marks written down first.

**Old and new versions:** a new device can hear an old one of either kind. An old phone still cannot
hear a new phone, nor an old Mac a new Mac, so both ends of those pairs need the update.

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
- Send each profile to a link listening for both, and require one delivery and no damaged-frame count
  from the receiver that could not read it. Measure decoding time and memory on a phone.
- Repeat the self-hearing tests on 14, with a late echo, with both ends starting together, and
  with a real reply near the discard margin.
- Movement needs a simulation that changes the sound itself during a frame. The tester in PR #264
  does. On `main`, the "moving phone" simulation only generates packet statistics, and the virtual
  channel only a steady clock error.
- On the air, when someone can be at the bench: two phones on the new defaults, and the Mac with each phone, at both
  volumes, and one iPhone.

## Not part of this proposal

An exchange takes 60 to 90 s mostly because about eleven control messages each fill a 4 s frame.
C does not change that.
The compact control frame is the candidate for it (#256).

## Review

An independent review checked this proposal against the sources on 2026-12-24. It led to the
comparison with profile 15, options E and F, the section on movement, the correction about the 3.0
plan, and the stricter checks. One of its points was declined: the Mac recovered none of its own
14 frames in the pair study, but the study traces that to the Mac's input losing the first frame
as a capture opens, not to the profile.

That review covered the first version. The recommendation changed to C afterwards, when the owner
questioned the lost speed, and the new version has not been independently reviewed.

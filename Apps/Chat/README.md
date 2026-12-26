# Cyrinx Chat sample

A small text chat for macOS, iOS and Android, built to show what using Cyrinx from an ordinary app is
like: messages wait, play, arrive or fail, and the app says which. It runs in two modes:

- **Simulated (the default).** Two pretend devices inside one app, with no microphone or speaker.
  Every platform supports it, and most of the tests use it.
- **Live, on macOS, Android and iPhone** (the iPhone only in Apple's simulator so far). Real sound, through the experimental
  [live link](../../docs/LIVE_LINK.md). What has and has not been tried is in [`LIVE.md`](LIVE.md).

The two platforms share a written specification: [`ENVELOPE.md`](ENVELOPE.md) defines the bytes of
one message, [`CONTRACT.md`](CONTRACT.md) defines the events, states and test scenarios, and the files
under `fixtures/` are examples that both implementations must match exactly. Where the live version
differs from the specification, [`LIVE.md`](LIVE.md) says how.

Labels such as C3-28 in the code and specifications are step numbers in the
[3.0 plan](../../docs/CYRINX_3_PLAN.md): C3-28 is the shared specification, C3-29 the Apple app,
C3-30 the Android app, and C3-31 the live version of both. C3-31 is only partly done: the apps use
the library's source in this repository, not an installable package.

## Security status — read this first

**The acoustic link is unauthenticated.** There is no identity
verification, no encryption, and no protection against a third party
listening to or injecting into the channel. `ChatMessageDisplayStatus
.delivered` means the transport acknowledged receipt of bytes — it is not
proof of who received them (see `CONTRACT.md` §1.5). Every build of this sample must show a persistent
**"Unauthenticated acoustic link"** notice
(`ChatAccessibilityID.unauthenticatedNotice` / `ChatTestTags
.unauthenticatedNotice`, see `CONTRACT.md` §5), and the sample must never
invite a user to send secrets, passwords, or anything sensitive through it.
This matches `docs/CYRINX_3_PLAN.md`'s release-checklist item "Security is
labeled unauthenticated in API docs, sample UI, and release notes."

## Scope

- Discover peers advertising the Cyrinx Chat service.
- Connect to one peer and exchange UTF-8 text messages (2 KiB body cap,
  see `ENVELOPE.md`).
- Exchange contact cards: a name with optional phones, emails, organization, web
  addresses and a note (`ENVELOPE.md` §11). The sample keeps your own card on
  the device, and saves a received one only through the system's own screen.
- Exchange small pictures, up to 1,024 pixels a side and 64 KiB, with progress,
  stop, and going on after a lost connection (`ENVELOPE.md` §12 and §13). A
  received picture stays covered until you tap it.
- Show queued / transmitting / delivered / failed state for every outgoing
  message.
- Show connection state plus a coarse directional link budget
  (`controlOnly`, `text`, `thumbnail`, `bulk`), backed by the numeric
  `ChatLinkBudget` (see `CONTRACT.md` §1.4).
- Explain permission, route, peer-loss, degradation, recovery, and
  repositioning actions in plain language.
- Offer a deterministic simulated transport
  (`SimulatedChatTransportClient`, `CONTRACT.md` §2) so the sample and its
  UI tests run without microphones, speakers, or two physical devices.
- Planned, not built: export a support bundle, with private content removed,
  from the diagnostics sheet.

Conversation state is in-memory only for 3.0.

## Non-goals

Accounts, cloud sync, background delivery, push notifications, read receipts,
typing indicators, contact identity, attachments other than small pictures, and
encryption. A contact card
is whatever its sender typed; it identifies nobody. The iPhone app
has not chatted by sound on a phone yet ([LIVE.md](LIVE.md)).

## Why the simulated version comes first

Neither `CyrinxChatKit` (Swift) nor the Kotlin `chatkit` module depends on the
Cyrinx library, and `chatkit` depends on no Android interface. Both test
against `SimulatedChatTransportClient` (`CONTRACT.md` §2): two clients in one
process exchanging real message bytes, driven by a pretend clock and a seeded
random generator, so the same seed, actions and clock steps give the same
events every time. Six scripted scenarios in
`CONTRACT.md` §3 (`happyPair`, `peerLoss`, `degradedThenRecovered`,
`sendFailure`, `duplicateIncoming`, `slowLink`) cover the behavior from end to
end without any audio hardware. The live version sits behind the same
`ChatTransportClient` interface.

## Directory map

| Path | Description | Status |
|---|---|---|
| [`README.md`](README.md) | This file: scope, security notice, simulator-first story, test commands. | present |
| [`ENVELOPE.md`](ENVELOPE.md) | Envelope v1 byte-layout spec, error taxonomy, golden-vector JSON schema, regeneration policy. | present |
| [`CONTRACT.md`](CONTRACT.md) | Platform-neutral app contracts (`ChatPeer`, `ChatEvent`, `ChatTransportClient`, ...), the simulated client, the six scenario scripts, the trace schema, and the accessibility-ID/launch-argument registry. | present |
| `fixtures/chat-envelope-golden.json` | Committed golden vectors for the envelope v1 codec (63 vectors: 15 decode, 48 error). Diffed in review, not a build artifact — see `ENVELOPE.md` §9. | present |
| `fixtures/tools/generate_golden.py` | Python-stdlib-only reference codec + fixture generator + `--self-test`. The third independent implementation of the codec, kept permanently as a diagnostic ("ship the spike"). | present |
| `fixtures/display-text.jsonl` | Peer-text display cases (input and expected visible form, as UTF-8 hex) read by both platforms' `ChatDisplayText` tests; written by `fixtures/tools/generate_display_text.py`. See `LIVE.md`. | committed — regenerate only with a change to the display rule |
| `fixtures/emoji-ranges.txt` | The Unicode Emoji property as hex ranges, embedded identically in both `ChatDisplayText` implementations and checked by their tests; written by `fixtures/tools/emoji_ranges.swift`. | committed — regenerate only with a change to the display rule |
| `fixtures/traces/` | Golden JSON-lines traces for the `happyPair` and `peerLoss` scenarios (`CONTRACT.md` §4), generated from the Swift implementation and checked byte-identical from Kotlin. | committed — seed 1; regenerate only together with a `CONTRACT.md` change |
| `CyrinxChatKit/` | Standalone Swift package (Swift Testing tests). Must not depend on the Cyrinx SDK package. | implemented — `swift test --package-path Apps/Chat/CyrinxChatKit` |
| `android/` | Gradle project, pure-JVM Kotlin module `chatkit` (JUnit tests), following `Apps/HIL/android`'s wrapper/toolchain conventions. Must not depend on Android APIs. | implemented — `cd Apps/Chat/android && ./gradlew check` |
| [`LIVE.md`](LIVE.md) | Both apps on the experimental live link: what is connected, the event mapping, where it differs from the contract, how to run it. | merged, experimental; two Android phones have chatted over the air (2026-12-25); the Mac app has no recorded over-the-air run in its present form |

### Live transport

- [The chat sample on the live link](LIVE.md): which pieces connect the Mac and Android chat apps to the C live link, how link events map to chat states, where the link and the contract differ, and the test and bench commands. (updated 2026-12-25; update when: the live link's protocol moves into the session engine, the packaged SDK (C3-27) replaces the repository-internal link, or another pair of devices is tried over the air)

## Test commands

Run these from the repository root. `gradlew check` also compiles a small consumer of the Kotlin
module under Java 17:

```console
swift test --package-path Apps/Chat/CyrinxChatKit
swift test --package-path Apps/Chat/apple/CyrinxChatApp
(cd Apps/Chat/android && ./gradlew check)
```

The golden-fixture generator's self-test (the third, Python, codec
implementation — the cross-language oracle):

```console
python3 -m venv .venv
.venv/bin/python Apps/Chat/fixtures/tools/generate_golden.py --self-test
```

In CI, the Swift suites run on a Mac when files under `Apps/Chat/` change
(`chat-c3-28.yml`). On every pull request that changes more than documents, Linux runs the Swift suites of
`CyrinxChatKit`, `CyrinxChatApp` and `CyrinxChatLive`, the Kotlin suites and the generator's self-test
(`linux-gates.yml`). There, a small package (`apple/LinuxStandIns`) takes the place of Apple's CryptoKit, and
pictures are not decoded.

See `ENVELOPE.md` §9 for the full regeneration policy (regeneration is
permitted only alongside a spec change, and the resulting JSON is
committed/diffed, not treated as disposable build output).

## The apps

- `apple/`: SwiftUI apps for iOS and macOS. `apple/generate.sh` makes the Xcode
  project. `CyrinxChatApp` holds the logic behind the screens, `CyrinxChatLive`
  the live version for macOS.
- `android/app/`: a Jetpack Compose app.

`fixtures/model-traces/` holds what the screens should show, step by step, for
the `happyPair` and `peerLoss` scenarios. Swift's `chat-model-trace-gen` writes
them and the Android tests must produce identical bytes. Regenerate them only
with a change to the specification, as for the other fixtures.

The apps follow the same specification but look native, so some things differ:

| | Apple | Android |
|---|---|---|
| "Unauthenticated acoustic link" notice | at the bottom | in a strip at the top |
| Keyboard shortcuts | on macOS, Return sends; Cmd-N disconnects a simulated session or restarts a live one | none |
| Icons | SF Symbols | Material Icons |
| Diagnostics | a modal sheet | a bottom sheet |

On both, some buttons show only an icon, with a label for screen readers. While
disconnected, both show the list of nearby devices and keep an unsent draft. By
sound, a conversation stays on the screen instead once something was said. If
another device than the first connects, the app asks before you write to it.

The Apple app also takes a launch argument of its own, `-chat.attachTo a` or
`-chat.attachTo b`, which picks the simulated device it shows. Its simulated
session types and sends messages by script and runs in real time, so that a
scenario can be watched. None of this is part of `CONTRACT.md`.

The tests that click through the screens need a Mac or iOS test destination, or
an Android emulator or device, so CI does not run them. It runs the tests of the
logic behind the screens.

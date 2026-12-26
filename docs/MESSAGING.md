# Messages by sound, for an app: `SoundMessenger`

## In plain English

`SoundMessenger` lets an app send and receive messages with only a speaker and a microphone. It asks for the
microphone, finds a nearby device that also runs Cyrinx, connects by itself, and tells you what became of
each message. You write no audio code and choose no signal formats.

There is one for Swift and one for Kotlin, with the same calls, events and rules; the few differences are
[listed below](#where-swift-and-kotlin-differ). Both are experimental: they are in the test version
`3.0.0-beta.1`, not in a package registry, and they can still change. They play real sound on a Mac and on Android 9 or newer.
**It has run with real sound once:** in 14 runs between two Android phones in a garage every message arrived and was
confirmed ([times and a fault](research/message-library-garage-2026-12-25.md)). With a Mac it has only been
run in simulation. The parts below it, the [live link](LIVE_LINK.md) and the audio code, have been tried with real
sound on their own; that page says how far.

## Try it without sound

Two messengers in one program, joined by a perfect and silent connection:

```swift
import CyrinxMessaging
import Foundation

let (mac, phone) = SoundMessenger.pair()

let receiving = Task {
    for await event in phone.events {
        if case .received(let message, _) = event { return String(decoding: message, as: UTF8.self) }
    }
    return "nothing"
}

try await mac.start()
try await phone.start()
for await event in mac.events {
    if case .connected(let connection) = event {
        try await mac.send(Data("Hello".utf8), on: connection)
        break
    }
}
print(await receiving.value)  // Hello
await phone.stop()
await mac.stop()
```

In Kotlin:

```kotlin
val (laptop, phone) = SoundMessenger.pair()
launch {
    laptop.events.collect {
        if (it is SoundMessenger.Event.Connected) laptop.send("Hello".toByteArray(), it.connection)
    }
}
laptop.start()
phone.start()
val hello = phone.events.filterIsInstance<SoundMessenger.Event.Received>().first()
println(String(hello.message)) // Hello
phone.stop()
laptop.stop()
```

It needs the library's C code. On a phone or an emulator that is there. In a unit test on a computer, it must
be built first: `cyrinx-messaging/build.gradle.kts` shows how.

The pair runs as fast as the processor allows, so this takes seconds. Success says nothing about real rooms.
With real sound, use `SoundMessenger()`, or `SoundMessenger(context)` in Kotlin, in place of the pair; the
calls are the same.

## What an app has to know

- **Anyone in earshot can receive what you send, and nothing proves who sent it.** There is no encryption.
  Treat what arrives as hostile, and ask the person before you save or open it.
- **It is slow, and people hear it.** [Add Cyrinx to your app](ADD_TO_YOUR_APP.md#how-long-a-message-takes)
  has the times.
- **You cannot choose who answers.** It connects to any device in earshot that runs Cyrinx, which may be
  using a different app. Put a mark of your own at the start of your messages.
- **A `Connection` is one meeting with one device.** `send` needs one, so a message can't go to a device that
  has since taken the first one's place. When a device comes back, that is a new connection, and nothing is
  sent again by itself.
- **Read `events` from one task for as long as the messenger runs.** Up to 16 received messages wait there and
  some more behind them: 14 in Swift, 8 in Kotlin. Beyond that, further messages are refused, and the other
  device may learn that but not why. If more than 1,024 events pile up, the messenger fails with
  `eventsNotRead`. What had arrived when a messenger stopped or failed can still be read afterwards.
- **Messages go out one at a time, in the order you queued them.** A short text waits for a long picture before it.
- **It never changes or checks the volume.** If nothing connects, look at that first.
- **A messenger runs once.** After `stop`, or after `failed`, make a new one.

### How a message ends

Every message that `send` accepts gets exactly one `sent` event:

| Outcome | What it means | Safe to send again? |
|---|---|---|
| `delivered` | The other device confirmed that it accepted the whole message. Its app may not have read it | No need |
| `notDelivered` | Delivery failed, as far as this device can tell; the reason says why. Normally the other app gets nothing | Yes, but check who you are connected to |
| `unconfirmed` | Nobody can tell. It may have arrived | It can arrive twice |
| `cancelled` | It was given up, by `cancel` or `stop`, before any of it was played | Yes |

If arriving twice would matter, put an identifier in your messages.

To match an outcome to its message, make the `SendID` first, note it, and pass it to `send`. The event can
come before `send` has returned to you.

`notDelivered` with the reason `refused` can mean that the other device has too many unread messages, or that
it could not finish or verify this one. The link cannot tell these apart yet. A message longer than the other device
accepts is ignored, not refused, and can end as `unconfirmed`.

### When a call is refused

`start` and `send` throw. A refused message was not sent and gets no `sent` event.

| Swift | Kotlin | What to do |
|---|---|---|
| `SendError.notConnected` | `NOT_CONNECTED` | That connection has ended, or the messenger is not running. While it runs, wait for the next `connected` |
| `SendError.empty`, `tooLong` | `EMPTY`, `TOO_LONG` | Send 1 to `maxMessageBytes` bytes (32,768 unless you change it on both devices, at most 65,536) |
| `SendError.tooManyWaiting` | `TOO_MANY_WAITING` | Wait for a `sent` event |
| `SendError.duplicateID` | `DUPLICATE_ID` | Make a new `SendID` for each message |
| `StartError.microphoneRefused` | `MICROPHONE_REFUSED` | Ask the person to allow the microphone |
| `StartError.soundUnavailable` | `SOUND_UNAVAILABLE` | The microphone or speaker can't be opened as needed; the message says why |
| `StartError.alreadyStarted` | `ALREADY_STARTED` | Make a new messenger |
| `StartError.notSupportedHere` | `NOT_SUPPORTED_HERE` | An iPhone, or Android 8 or older |
| `StartError.invalidConfiguration` | `INVALID_CONFIGURATION` | `maxMessageBytes` is out of range |

### Stopping

`stop()` first tries to say goodbye, and to deliver a confirmation that the other device may still be waiting
for. Neither is certain to be heard. It may have to wait for its turn, so it can take a while: at most 30 seconds of
sound unless you choose another limit, and then up to 10 more for the last sound to play out. With a limit of
0 it skips the goodbye, and the other device can take up to two and a half minutes to notice.

You can call it while `start()` is still opening the sound, and before `start()`: either way that
messenger is over. If the task that called `start()` is cancelled
before the sound is open, nothing stays open either.

Always call it. In Swift, letting go of the messenger stops the sound at once, without a goodbye. In Kotlin
nothing else stops it. It suspends, so call it from a scope that outlives the screen; if that coroutine is
cancelled, the stopping still goes on.

### Where Swift and Kotlin differ

| | Swift | Kotlin |
|---|---|---|
| Messages on their way at once | 7 | 4 |
| Received messages that can wait unread | 30 | 24 |
| Letting go of a messenger without `stop` | Ends it, with an outcome for every message | It runs on |
| A cancelled `start` | Can be tried again | Stops the messenger |

## On a Mac

- macOS 13 or newer, and a microphone and speaker that run at 48,000 samples a second.
- `NSMicrophoneUsageDescription` in `Info.plist`, and Xcode's Audio Input box: under App Sandbox it is the
  `com.apple.security.device.microphone` entitlement, under Hardened Runtime
  `com.apple.security.device.audio-input`.
- Call `start()` after the person chose to use sound: it asks for the microphone if the app has not yet.

On an iPhone the library compiles, and `start` throws `notSupportedHere`, because live sound there is not
ready.

## On Android

- Android 9 or newer. Build the library with your app: include the two modules
  [`cyrinx-audio`](../Apps/HIL/android/cyrinx-audio) and
  [`cyrinx-messaging`](../Apps/HIL/android/cyrinx-messaging) the way
  [Add Cyrinx to your app](ADD_TO_YOUR_APP.md#android) shows.
- Ask the person for `RECORD_AUDIO` before `start()`, which throws `MICROPHONE_REFUSED` without it. The library
  adds the permission to your manifest.
- Android takes the microphone away from an app that has left the screen, so call `stop()` then.
- `start`, `send`, `cancel` and `stop` suspend, because the link may be busy decoding. They are safe to call
  from the main thread.
- `device` is `PHONE` unless you say otherwise.

## How it is built

`SoundMessenger` sits on one C [live link](LIVE_LINK.md), which does the finding, the turns, the retries and
the receipts. Every 10 ms, in the background, it serves the link, turns what happened into events, and takes
received messages from the link's own store, so a lost notice can't lose a message. A computer sends
profile 12 and a phone profile 14, and each listens for both, so any two devices can find each other. Only
`MessengerLink.swift` and `MessengerLink.kt` know those numbers.

## What was tested

SIMULATED only. In [Swift](../Tests/CyrinxMessagingTests/SoundMessengerTests.swift) and in
[Kotlin](../Apps/HIL/android/cyrinx-messaging/src/sharedTest/java/com/dweekly/cyrinx/messaging/SoundMessengerPairTest.kt),
two joined messengers exchange messages both ways, each with one outcome, and a device that stops right after
a message arrived still confirms it. Messages that arrived but were not read survive `stop`. Two phones find
each other, and in Swift also two Macs. Other tests check that refused microphones, sound that stops, unread
events, bad messages and stopping during `start` end the way this page says. The pair has no echo, noise or
loss, and nothing here has been tried with real sound. Both pairs run in CI, the Kotlin one on Linux with the
C code and its JNI layer built for that computer.

# Add Cyrinx to your app

## In plain English

This guide shows how to let two copies of your app find each other and swap short messages, such as a contact
card, using only their speakers and microphones. A small library, `SoundMessenger`, does the work on a Mac and
on Android. You can run it silently first, without a second device.

It is a preview. The library is on `main`, not in a release, and can still change. It was tested in simulation
only. The parts below it have been tried with real sound, and that is what the numbers here describe. Expect
to wait. In [timed tests on one desk](research/cold-start-matrix-2026-12-02.md), a Mac and a phone swapped a
short text each way, with both confirmed, within 90 seconds in 15 of 20 tries. Two phones, with their formats
set by hand, managed it in 8 of 10. A confirmation typically came about 70 seconds after the start. Since then
the code listens for both formats by itself, and on 2026-12-24 the two phones, at full volume, managed it in
[7 of 8 tries](LIVE_LINK.md). In the eighth the second confirmation came after 141 seconds.

## Will it do what you need?

| Your app runs on | What you can add today |
|---|---|
| Mac, macOS 13 or newer | Finding a device, connecting, messages and receipts, with real sound |
| Android 9 or newer | The same, by building this repository's libraries with your app. The parts below the messaging library were tried on a Pixel 7a (Android 17) and a Moto G (Android 16) |
| iPhone, iOS 17 or newer | Turning bytes into sound samples and back. Code for playing, recording, connecting and receipts is on `main`, but it has only run in simulation, never on an iPhone |
| Another system with a C11 compiler, threads and lock-free 32- and 64-bit atomics | The same C code, if you supply the playing and recording |

A Mac can talk to an Android phone, and two Android phones can talk to each other. Two Macs can in simulation,
but have never been tried with real sound. You do not choose signal formats: the library does. If you copied
`SoundLink.swift` from an earlier version of this guide, the library replaces it.

**It is slow.** Allow a minute or two to connect. After that a contact card or a small picture takes roughly
half a minute to a minute, in simulation. [The times, and a faster setting](#how-long-a-message-takes), are
further down.

## Before you ship it

- **Anyone in earshot can receive what you send, and nothing proves who sent it.** Messages are not encrypted.
  Do not send passwords, keys or payment details. Tell people this before they share a contact card.
- **Treat what arrives as hostile.** Check its size and format, and ask the person before you save or open it.
- **People will hear it.** There is no silent mode. Let the person start it, and show that it is on.
- **You cannot choose who answers.** The library connects to any nearby device that runs Cyrinx, which may
  belong to another app. Start your messages with a mark of your own. Show the person what arrived, and let
  them decide.
- **Test on your own devices.** The results above come from one Mac and two Android phones on one desk, in one
  room. Moving devices, noisy rooms and other rooms have not been tested with real sound.

## Try it without sound

On a Mac with Swift 6:

```sh
git clone https://github.com/dweekly/cyrinx.git && cd cyrinx
swift run -c release cyrinx-example-add-to-your-app
```

Two devices inside one program swap contact cards through memory. It prints something like this, in a few
seconds:

```text
Mac: connected
Phone: connected
Phone: received 94 bytes
Mac: my card: delivered
Mac: received 91 bytes
Phone: my card: delivered
Both cards arrived.
```

The order changes from run to run. With real sound the same exchange takes a minute or more.

## Mac

[`main.swift`](../Examples/AddToYourApp/main.swift) is the whole program that you just ran, in about 100
lines.

**1. Add the package.** You need Swift 6 and macOS 13 or newer. The library is not in version 2.0, so point at
`main`. For anything you ship, use a commit that you have tested instead of the branch.

In Xcode, choose File, then Add Package Dependencies, enter `https://github.com/dweekly/cyrinx.git`, choose
the branch `main`, and add `CyrinxMessaging` to your app. In a `Package.swift`:

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.macOS(.v13)],  // without this line it does not build
    dependencies: [
        .package(url: "https://github.com/dweekly/cyrinx.git", branch: "main")
    ],
    targets: [
        .executableTarget(
            name: "MyApp",
            dependencies: [.product(name: "CyrinxMessaging", package: "cyrinx")])
    ]
)
```

**2. Allow the microphone.** Add `NSMicrophoneUsageDescription` to `Info.plist`, with a sentence that tells
the person why. A sandboxed app also needs the `com.apple.security.device.audio-input` entitlement. `start`
asks the person, so call it after they chose to use sound.

**3. Start, and read the events.**

```swift
import CyrinxMessaging
import Foundation

func swapCards(_ messenger: SoundMessenger, myCard: Data) async throws {
    var sent: SoundMessenger.SendID?
    try await messenger.start()
    for await event in messenger.events {
        switch event {
        case .connected(let connection):
            if sent == nil {  // once only: the next connection may be to somebody else
                let id = SoundMessenger.SendID()
                sent = id
                try await messenger.send(myCard, on: connection, id: id)
            }
        case .received(let message, _):
            print("Received \(message.count) bytes")  // check them, then ask the person
        case .sent(_, let outcome):
            print("My card: \(outcome)")
        case .failed(let failure):
            print("Stopped by itself: \(failure)")
        default: break
        }
    }
}
```

Call it with `SoundMessenger()` for real sound. The loop ends when the messenger has stopped, so run it in a
`Task`, and keep the messenger where your Stop button can reach it.

**4. Look at how each message ended.** Every message gets exactly one outcome:

- `delivered`: the other device confirmed that it has the whole message. That does not say that its app saved
  it or that anybody saw it, and a confirmation can be faked.
- `notDelivered`: the other device does not have all of it. You can send it again.
- `unconfirmed`: it may have arrived. Sending it again could deliver it twice, so put an identifier in your
  messages if that would matter.
- `cancelled`: it was given up before any of it was played.

**5. Stop with `await messenger.stop()`.** It first delivers a confirmation that the other device may still be
waiting for, so it can take up to about 40 seconds. Quitting without it can leave that device not knowing that
its message arrived. A messenger runs once: make a new one to start again.

[MESSAGING.md](MESSAGING.md) has every event, limit and error.

### Try it with a phone

`--play-sound` runs the example with the Mac's real speaker and microphone. macOS asks to let the terminal use
the microphone. This mode has been compiled but not yet run with sound.

The other end can be the project's test app on an Android phone. Install its debug build as
[Apps/HIL/android/README.md](../Apps/HIL/android/README.md) says, allow the microphone, keep the phone
unlocked with the app on screen, and start it at about the same time:

```sh
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id card-1 \
    --ei seconds 240 --es send_text "'hello from the phone'" --ei channels 2
```

The Mac's side worked when it prints `Both cards arrived`. That does not show that the phone heard the Mac's
last confirmation. For that, look in the phone's `card-1.summary.json` for `outbound_outcome` with the value
`receipt-confirmed`. `send_text` matters: without it the phone sends nothing, and the Mac waits until its four
minutes are over.

## Android

**1. Install the tools.** There is no package to download, so your build compiles the libraries from this
repository. You need Android SDK platform 37, NDK 27.2.12479018 and CMake 4.1.2 from Android Studio's SDK
Manager, and Java 17.

**2. Bring in the repository,** for example as a Git submodule at `third_party/cyrinx`, and include its two
libraries. Add the lines below to the blocks your files already have:

```kotlin
// settings.gradle.kts
include(":cyrinx-audio", ":cyrinx-messaging")
project(":cyrinx-audio").projectDir = file("third_party/cyrinx/Apps/HIL/android/cyrinx-audio")
project(":cyrinx-messaging").projectDir = file("third_party/cyrinx/Apps/HIL/android/cyrinx-messaging")

// build.gradle.kts at the top of your project
plugins {
    id("com.android.library") version "9.2.1" apply false // the version your app plugin uses
}

// your app's build.gradle.kts, with minSdk 28 or higher
dependencies {
    implementation(project(":cyrinx-messaging"))
}
```

This repository is tested with Android plugin 9.2.1. The libraries need version 9 or newer, which compiles
Kotlin without a separate plugin.

Android Studio knows where the SDK is. To build from a terminal, set `ANDROID_HOME` to it, or write
`sdk.dir=` and its path in `local.properties`. The first build prints CMake deprecation warnings and says that
it cannot strip `libcyrinx_audio.so`; both are harmless.

**3. Ask for the microphone** at run time, before you start. The library adds `RECORD_AUDIO` and
`MODIFY_AUDIO_SETTINGS` to your app's permissions; the person must still allow the microphone.

**4. Start, and read the events.**

```kotlin
import com.dweekly.cyrinx.messaging.SoundMessenger

suspend fun swapCards(messenger: SoundMessenger, myCard: ByteArray) {
    var sent = false
    messenger.start()
    messenger.events.collect { event ->
        when (event) {
            is SoundMessenger.Event.Connected ->
                if (!sent) { // once only: the next connection may be to somebody else
                    sent = true
                    messenger.send(myCard, event.connection)
                }
            is SoundMessenger.Event.Received ->
                println("Received ${event.message.size} bytes") // check them, then ask the person
            is SoundMessenger.Event.Sent -> println("My card: ${event.outcome}")
            is SoundMessenger.Event.Failed -> println("Stopped by itself: ${event.failure}")
            else -> {}
        }
    }
}
```

Call it with `SoundMessenger(context)`. Messages end in the same four ways as on a Mac.

**5. Stop when your app leaves the screen,** because Android then takes the microphone away. Call
`messenger.stop()` from a coroutine scope that outlives the screen. Nothing else stops it: a messenger that
you let go of keeps the microphone and the speaker.

## How long a message takes

Slower than the project's headline speed, by a lot. The 65.9 kbps benchmark is a phone resting on the laptop,
sending one way without a pause for replies. Between devices apart on a desk, a 10,000-byte picture takes
roughly 30 to 60 seconds once connected, or about 2 kbps, in simulation. With the default settings a short
text takes nearly as long.

| Once connected, until the message is confirmed | Mac to phone | Phone to Mac |
|---|---|---|
| A contact card (90 bytes), simulated | 30 to 44 seconds | 31 to 45 seconds |
| A small picture (10,000 bytes), simulated | 30 to 44 seconds | 44 to 58 seconds |
| Sound that the picture itself needs, calculated | 8 seconds | 21 seconds |

The first two rows are 30 simulated runs each, on 2026-12-24, with no echo or noise, so expect real rooms to
be slower. Times with real sound have not been measured for a picture. To try a file of your own, silently, on
a Mac: `swift run -c release cyrinx-air-link --dry-run --send-file photo.jpg`. It counts from the start, so it
includes the time to connect, and simulates a little echo and noise.

Much of the wait is not the message: a contact card needs only 8 seconds of sound. The devices take turns, and
with the default settings every "your turn" and "got it" is a sound of about 4 seconds, however little it
says. The desk formats also carry less than the benchmark one, partly because they have long guard times for
echoes: at most about 21 kbps from the Mac and 5 kbps from a phone.

A faster way to send short texts exists, but it is **off by default**, and `SoundMessenger` does not use it
yet. "Your turn" and "got it" shrink to under a second, and a text of up to 238 bytes, counting anything your
app adds, travels in one sound of about 1.2 seconds. This was measured with real sound on 2026-12-24, between
two phones lying still at full volume in one quiet garage. Each sent one 40-byte text as soon as it connected:

| Median (range), in seconds | Default settings, 6 starts | Faster setting, 12 starts |
|---|---|---|
| One 40-byte text, from sending to confirmed | 26 (19 to 38) | 5.3 (4.4 to 6.3) |
| From starting the second phone until a text each way is confirmed | 58 (53 to 64) | 19 (12 to 51) |

Every start in that trial passed. Later texts can take longer, because a phone may have to wait for its turn:
in one conversation of ten more texts, the phone that opened the connection got its confirmations after 6.2
seconds and the other after 13.8 (medians). The setting has not been tried with a Mac, in another room or with
moving devices. Longer messages still travel in the longer sounds; that has been simulated with this setting,
but not measured with real sound.

The library has changed since that trial. Once both sides are quiet, the phone that did not open the
connection no longer waits for its turn, and a confirmation, a text and "your turn" can share one sound. In
simulation a 40-byte text is now confirmed in 2.9 seconds for the phone that opened the connection and 2.5 for
the other (medians). **These are not yet measured with real sound**, so expect real times to differ.

To use it you have to work with the [live link](LIVE_LINK.md) below the library, and choose it on both devices
before connecting, because they do not negotiate it. In C or Swift, set `bearer` to `CYRINX_LINK_BEARER_MFSK`
and `control_geometry` to `CYRINX_CONTROL_GEOMETRY_COMPACT`. On Android, set `bearerMfsk = true` and `geometry
= 4` in `LinkConfig`. [The live link page](LIVE_LINK.md#bearer-mapping-and-airtime) explains it.

A message can have up to 32,768 bytes. For more, raise `maxMessageBytes` on both devices, to at most 65,536.

The sample chat apps can send small pictures, in simulation so far: no picture has crossed the air yet, and
the iPhone app has only a simulated chat. They shrink each picture to one of three sizes, at most 5,361,
10,817 or 32,451 bytes, send large ones in parts, and check what arrives before showing it. In a simulation
with mild echo and no loss, 5,361 bytes took 30 seconds from a Mac to a phone, from connecting until the Mac
heard that the bytes had arrived. The [picture
format](../Apps/Chat/ENVELOPE.md#12-picture-part-body-kind-0x03) and [more
times](../Apps/Chat/LIVE.md#pictures) are written down if you want to do the same.

## iPhone, and turning bytes into sound yourself

The codec is in version 2.0 for iOS 17 and newer: it turns bytes into sound samples and a recording back into
bytes. An earlier Swift version of the decoder was [measured on an iPhone](IOS_HIL.md); the released one has
not been. If you use the codec alone, your app must play and record the sound, find the other device and send
again what was lost. Start with [Using the library](../README.md#using-the-library-swiftpm). For devices apart
on a desk use [`BatchPHY`](BATCH_PHY.md#desk-profiles) from `main`.

`SoundMessenger` compiles for an iPhone, but `start` throws `notSupportedHere`. Code that plays, records and
connects on an iPhone is on `main`, below the library, and has never run on one. Connections and receipts were
tested with generated sound; in the iOS simulator the audio code ran with nobody at the other end. So treat it
as something to try, not to ship. Even `LiveLinkAudioIO.plan` takes over your app's audio settings and can
stop other apps' sound: [what it changes and what your app must do](APPLE_AUDIO.md#ios).

## C, on any other system

[`cyrinx_link.h`](../Sources/CCyrinx/include/cyrinx/cyrinx_link.h) is the whole link, with no audio code in
it. It needs C11 and lock-free 32- and 64-bit atomics.
[`MessengerLink.swift`](../Sources/CyrinxMessaging/MessengerLink.swift) shows the calls you need. Your code
supplies microphone samples with `cyrinx_link_push_capture`, plays the single-channel samples that
`cyrinx_link_render` writes, and calls `cyrinx_link_service` from one other thread. Compile the `.c` files in
`Sources/CCyrinx` and `Sources/CCyrinx/kissfft` with `kiss_fft_scalar=double` defined, and link the maths
library. The [Android build file](../Apps/HIL/android/cyrinx-audio/src/main/cpp/CMakeLists.txt) is a working
example.

## When it does not work

- **Nothing connects.** Check that the volume is up and that the devices are still, close and not facing away
  from each other. Give it two minutes. If you use the live link without the library, check that each device
  listens for the format that the other sends.
- **It connects but messages are not confirmed.** Try a shorter message, and move the devices closer.
- **`start` says that the sound can't be used, on a Mac.** Set the input and output to 48,000 Hz in Audio MIDI
  Setup, or choose the built-in devices.
- **The build says that `CyrinxMessaging` "requires minimum platform version 13.0".** Add the `platforms` line
  shown above.
- **Gradle says "SDK location not found".** Set `ANDROID_HOME`, as described under Android.
- **Still stuck.** [LIVE_LINK.md](LIVE_LINK.md) explains the link in depth, lists its limits and says what has
  and has not been shown.

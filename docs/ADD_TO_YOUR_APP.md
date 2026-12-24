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
- **You cannot choose who answers.** The library connects to any nearby device that uses Cyrinx with the same
  settings, as every app with `SoundMessenger` does, so it may belong to another app. Start your messages with
  a mark of your own. Show the person what arrived, and let them decide.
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

The order changes from run to run. This swap has not been timed with real sound. In earlier tests on one desk, the
parts below the library typically took about 70 seconds to swap two short texts.

## Mac

[`main.swift`](../Examples/AddToYourApp/main.swift) is the whole program that you just ran, in about 120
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
the person why. In Xcode, under Signing & Capabilities, tick Audio Input wherever it appears: under App Sandbox
([`com.apple.security.device.microphone`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.microphone))
and under Hardened Runtime
([`com.apple.security.device.audio-input`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input)).
The microphone and speaker must run at 48,000 Hz, which Audio MIDI Setup shows. `start`
asks the person, so call it after they chose to use sound.

**3. Start, and read the events.**

```swift
import CyrinxMessaging
import Foundation

func swapCards(_ messenger: SoundMessenger, myCard: Data) async throws {
    var partner: SoundMessenger.Connection?  // the one connection that this swap belongs to
    try await messenger.start()
    for await event in messenger.events {
        switch event {
        case .connected(let connection) where partner == nil:
            do {
                try await messenger.send(myCard, on: connection)
                partner = connection
            } catch SoundMessenger.SendError.notConnected {
                // It left before anything was sent. Wait for the next device.
            }
        case .received(let message, let connection) where connection == partner:
            print("Received \(message.count) bytes")  // check them, then ask the person
        case .sent(_, let outcome):
            print("My card: \(outcome)")
        case .disconnected(let connection) where connection == partner:
            await messenger.stop()  // the next device may be somebody else's: let the person decide
        case .failed(let failure):
            print("Stopped by itself: \(failure)")
        default: break
        }
    }
}
```

Keep the messenger where your Stop button can reach it, and run the swap in a `Task`:

```swift
let messenger = SoundMessenger()  // real sound
Task {
    do { try await swapCards(messenger, myCard: card) } catch { print(error.localizedDescription) }
    await messenger.stop()  // also after an error; does nothing if it has stopped already
}
```

The loop ends when the messenger has stopped, by your button, by itself, or because the other device left.

**4. Look at how each message ended.** Every message that `send` accepts gets exactly one outcome:

- `delivered`: the other device confirmed that it has the whole message. That does not say that its app saved
  it or that anybody saw it, and a confirmation can be faked.
- `notDelivered`: the other device does not have all of it. You can send it again.
- `unconfirmed`: it may have arrived. Sending it again could deliver it twice, so put an identifier in your
  messages if that would matter.
- `cancelled`: it was given up before any of it was played.

**5. Stop with `await messenger.stop()`.** It first tries to send a confirmation that the other device may still
be waiting for, so it can take up to about 40 seconds. Quitting without it can leave that device not knowing
that its message arrived. A messenger runs once: make a new one to start again.

[MESSAGING.md](MESSAGING.md) has the limits, the errors and the finer rules.

### Try it with a phone

`--play-sound` runs the example with the Mac's real speaker and microphone. macOS asks to let the terminal use
the microphone. This mode has been compiled but not yet run with sound.

The other end can be the project's test app on an Android phone. Install its debug build as
[Apps/HIL/android/README.md](../Apps/HIL/android/README.md) says, allow the microphone, keep the phone
unlocked with the app on screen, and start it at about the same time:

```sh
run="card-$(date +%s)"  # a new name each time: the app refuses one it has used
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id "$run" \
    --ei seconds 240 --es send_text "'hello from the phone'" --ei channels 2
```

The phone sends that short text instead of a card. The Mac's side worked when it prints `My card was confirmed,
and the same device sent me a message.` That does not show that the phone heard the Mac's last confirmation. For
that, look for `outbound_outcome` with the value `receipt-confirmed` once the phone is done:

```sh
adb exec-out run-as com.dweekly.cyrinxhil cat "files/$run.summary.json"
```

`send_text` matters: without it the phone sends nothing, and the Mac waits for four minutes and then stops.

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

This repository is tested with Android plugin 9.2.1 and Gradle 9.4.1; start with those if a build fails. The
plugin must be version 9 or newer, which compiles Kotlin without a separate plugin. The phone must be able to
record two channels at 48,000 Hz and play at 48,000 Hz. `start` throws `SOUND_UNAVAILABLE` when it can't.

Android Studio knows where the SDK is. To build from a terminal, set `ANDROID_HOME` to it, or write
`sdk.dir=` and its path in `local.properties`. The first build prints CMake deprecation warnings and says that
it cannot strip `libcyrinx_audio.so`; both are harmless.

**3. Ask for the microphone** at run time, before you start. The library adds `RECORD_AUDIO` and
`MODIFY_AUDIO_SETTINGS` to your app's permissions; the person must still allow the microphone.

**4. Start, and read the events.**

```kotlin
import com.dweekly.cyrinx.messaging.SoundMessenger

suspend fun swapCards(messenger: SoundMessenger, myCard: ByteArray) {
    var partner: SoundMessenger.Connection? = null // the one connection that this swap belongs to
    try {
        messenger.start()
        messenger.events.collect { event ->
            when (event) {
                is SoundMessenger.Event.Connected -> if (partner == null) {
                    try {
                        messenger.send(myCard, event.connection)
                        partner = event.connection
                    } catch (e: SoundMessenger.SendException) {
                        // It left before anything was sent: wait for the next device.
                        if (e.reason != SoundMessenger.SendException.Reason.NOT_CONNECTED) throw e
                    }
                }
                is SoundMessenger.Event.Received -> if (event.from == partner) {
                    println("Received ${event.message.size} bytes") // check them, then ask the person
                }
                is SoundMessenger.Event.Sent -> println("My card: ${event.outcome}")
                is SoundMessenger.Event.Disconnected ->
                    if (event.connection == partner) messenger.stop() // let the person decide what next
                is SoundMessenger.Event.Failed -> println("Stopped by itself: ${event.failure}")
                else -> {}
            }
        }
    } finally {
        messenger.stop() // also after an error or when cancelled; does nothing if it has stopped already
    }
}
```

Call it with `SoundMessenger(context)`, and catch `SoundMessenger.StartException` around it: it is thrown when the
microphone is not allowed or cannot be opened. Messages end in the same four ways as on a Mac.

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
be slower. Times with real sound have not been measured for a picture. To try a file of your own, of up to
32,768 bytes, silently on a Mac:

```sh
swift run -c release cyrinx-air-link --dry-run --send-file photo.jpg
```

It simulates a little echo and noise. The time it prints counts from the start, so it includes connecting, and 6
seconds of waiting at the end.

Much of the wait is not the message: by calculation, a contact card needs only 8 seconds of sound. The devices
take turns, and with the default settings every "your turn" and "got it" is a sound of about 4 seconds, however
little it says. The desk formats also carry less than the benchmark one, partly because they have long guard
times for echoes: by calculation, at most about 21 kbps from the Mac and 5 kbps from a phone in the formats
that the library uses.

A faster way to send short texts exists, but it is **off by default**, and `SoundMessenger` does not use it yet.
"Your turn" and "got it" shrink to under a second. A text of up to 238 bytes, counting anything your app adds,
travels in one sound of 0.8 or 1.2 seconds, where the default needs two of about 4 seconds. This was
[measured with real sound](research/garage-short-sounds-2026-12-24.md) on 2026-12-24, between two phones lying
still in one quiet garage, with 40-byte texts:

| Median (range), in seconds | Default settings | Faster setting |
|---|---|---|
| From starting the second phone until a text each way is confirmed, about half volume, 6 starts each | 57.8 (53.2 to 64.3) | 12.4 (10.9 to 15.7) |
| A text in a conversation under way, from sending to confirmed, full volume, 36 texts | not measured | 3.0 (2.9 to 3.5) for the phone that opened the connection, 2.7 (2.6 to 2.9) for the other |

Every start and every text in the table succeeded, but a failure that happens once in twenty tries could have been
missed. Full volume gave much the same times to connect and swap. In the conversations each text was sent 3
seconds after the other phone's text arrived. The faster runs also listened for phones only, where the default
listens for Macs too; for texts this short that should make little difference. The setting has not been tried with
a Mac, in another room or with moving devices. Longer messages still travel in the longer sounds; that has been
simulated with this setting, but not measured with real sound.

To use it you have to work with the [live link](LIVE_LINK.md) below the library, and choose it on both devices
before connecting, because they do not negotiate it. In C or Swift, set `bearer` to `CYRINX_LINK_BEARER_MFSK`
and `control_geometry` to `CYRINX_CONTROL_GEOMETRY_COMPACT`. On Android, set `bearerMfsk = true` and
`geometry = 4` in `LinkConfig`, and make your app depend on `:cyrinx-audio` directly. [The live link
page](LIVE_LINK.md#bearer-mapping-and-airtime) explains it.

A `SoundMessenger` message can have up to 32,768 bytes. For more, raise `maxMessageBytes` on both devices, to
at most 65,536.

The sample chat apps can send small pictures, in simulation so far: no picture has crossed the air yet, and
the iPhone app has only a simulated chat. They shrink each picture to one of three sizes, at most 5,361,
10,817 or 32,451 bytes, send large ones in parts, and check what arrives before showing it. In a simulation
with mild echo and no loss, 5,361 bytes took 30 seconds from a Mac to a phone, from connecting until the Mac
heard that the bytes had arrived. The
[picture format](../Apps/Chat/ENVELOPE.md#12-picture-part-body-kind-0x03) and
[more times](../Apps/Chat/LIVE.md#pictures) are written down if you want to do the same.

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
it. It needs C11, POSIX or Windows threads, lock-free 32- and 64-bit atomics, and GCC's or Clang's built-in
atomic functions. [`MessengerLink.swift`](../Sources/CyrinxMessaging/MessengerLink.swift) shows the calls you
need. Your code supplies microphone samples with `cyrinx_link_push_capture`, plays the single-channel samples
that `cyrinx_link_render` writes, and calls `cyrinx_link_service` from one other thread. Compile the `.c`
files in `Sources/CCyrinx` and `Sources/CCyrinx/kissfft` with `kiss_fft_scalar=double` defined and `kissfft`
and `include` among the include folders, and link the maths library. The [Android build
file](../Apps/HIL/android/cyrinx-audio/src/main/cpp/CMakeLists.txt) is a working example.

## When it does not work

- **Nothing connects.** Check that the volume is up and that the devices are still, close and not facing away
  from each other. Give it two minutes. If you use the live link without the library, check that each device
  listens for the format that the other sends.
- **It connects but messages are not confirmed.** Try a shorter message, and move the devices closer.
- **`start` says that the sound can't be used, on a Mac.** Set the input and output to 48,000 Hz in Audio MIDI
  Setup, or choose the built-in devices.
- **The build says that `CyrinxMessaging` "requires minimum platform version 13.0".** Add the `platforms` line
  shown above.
- **`start` throws `SOUND_UNAVAILABLE` on Android.** Another app may hold the microphone, or the phone cannot
  record two channels at 48,000 Hz.
- **Gradle says "SDK location not found".** Set `ANDROID_HOME`, as described under Android.
- **Still stuck.** [LIVE_LINK.md](LIVE_LINK.md) explains the link in depth, lists its limits and says what has
  and has not been shown.

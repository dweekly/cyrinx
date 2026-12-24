# Add Cyrinx to your app

## In plain English

This guide shows how to let two copies of your app find each other and swap short messages, such as a
contact card, using only their speakers and microphones. The Swift code to copy is one file, and it comes
with a silent program that you can run first.

It is a preview. The part that finds devices and confirms messages is on `main`, not in a release, and
can still change. Expect to wait. In [timed tests on one desk](research/cold-start-matrix-2026-12-02.md),
a Mac and a phone swapped a short text each way, with both confirmed, within 90 seconds in 15 of 20 tries.
Two phones, with their formats set by hand, managed it in 8 of 10. A confirmation typically came about 70
seconds after the start. Since then the code listens for both formats by itself, and on 2026-12-24 the two
phones, at full volume, managed it in [7 of 8 tries](LIVE_LINK.md). In the eighth the second confirmation came
after 141 seconds.

## Will it do what you need?

| Your app runs on | What you can add today |
|---|---|
| Mac, macOS 13 or newer | Finding a device, connecting, messages and receipts, with real sound |
| Android 9 or newer | The same, by building this repository's library with your app. Tried on a Pixel 7a (Android 17) and a Moto G (Android 16) |
| iPhone, iOS 17 or newer | Turning bytes into sound samples and back. Code for playing, recording, connecting and receipts is on `main`, but it has only run in simulation, never on an iPhone |
| Another system with a C11 compiler, threads and lock-free 32- and 64-bit atomics | The same C code, if you supply the playing and recording |

A Mac can talk to an Android phone, and two Android phones can talk to each other. Two Macs can in
simulation, but have never been tried with real sound. Each kind of device sends in one format and listens
for both. If you copied `SoundLink.swift` before it set `second_rx_profile_id`, copy it again on both
devices: the earlier file listened for one format only.

### How long a message takes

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
be slower. Times with real sound have not been measured for a picture. Try a size yourself, silently:
`swift run -c release cyrinx-example-add-to-your-app --time-message 10000`.

Much of the wait is not the message: a contact card needs only 8 seconds of sound. The devices take turns, and
with the default settings every "your turn" and "got it" is a
sound of about 4 seconds, however little it says. The desk formats also carry less than the benchmark
one, partly because they have long guard times for echoes: at most about 21 kbps from the Mac and 5 kbps from
a phone.

A faster way to send short texts is in the library, but **off by default**, so the example does not use it.
"Your turn" and "got it" shrink to under a second, and a text of up to 238 bytes, counting anything your app
adds, travels in one sound of about 1.2 seconds. This was measured with real sound on 2026-12-24, between two
phones lying still at full volume in one quiet garage. Each sent one 40-byte text as soon as it connected:

| Median (range), in seconds | Default settings, 6 starts | Faster setting, 12 starts |
|---|---|---|
| One 40-byte text, from sending to confirmed | 26 (19 to 38) | 5.3 (4.4 to 6.3) |
| From starting the second phone until a text each way is confirmed | 58 (53 to 64) | 19 (12 to 51) |

Every start in that trial passed. Later texts can take longer, because a phone may have to wait for its turn:
in one conversation of ten more texts, the phone that opened the connection got its confirmations after 6.2
seconds and the other after 13.8 (medians). The setting has not been tried with a Mac, in another room or with
moving devices. Longer messages still travel in the longer sounds; that has been simulated with this setting,
but not measured with real sound.

The library has changed since that trial. Once both sides are quiet, the phone that did not open the connection
no longer waits for its turn, and a confirmation, a text and "your turn" can share one sound. In simulation a
40-byte text is now confirmed in 2.9 seconds for the phone that opened the connection and 2.5 for the other
(medians). **These are not yet measured with real sound**, so expect real times to differ.

To use it, choose it on both devices before connecting, because they do not negotiate it. In C or Swift, set
`bearer` to `CYRINX_LINK_BEARER_MFSK` and `control_geometry` to `CYRINX_CONTROL_GEOMETRY_COMPACT`. On Android,
set `bearerMfsk = true` and `geometry = 4` in `LinkConfig`.
[Live link](LIVE_LINK.md#bearer-mapping-and-airtime) explains it.

`SoundLink.swift` accepts messages of up to 4,096 bytes. For a picture, raise `maxMessageBytes` on both
devices, to at most 65,536.

The sample chat apps can send small pictures, in simulation so far: no picture has crossed the air yet, and
the iPhone app has only a simulated chat. They shrink each picture to one of three sizes, at most 5,361,
10,817 or 32,451 bytes, send large ones in parts, and check what arrives before showing it. In a simulation
with mild echo and no loss, 5,361 bytes took 30 seconds from a Mac to a phone, from connecting until the
Mac heard that the bytes had arrived. The
[picture format](../Apps/Chat/ENVELOPE.md#12-picture-part-body-kind-0x03) and
[more times](../Apps/Chat/LIVE.md#pictures) are written down if you want to do the same.

## Before you ship it

- **Anyone in earshot can receive what you send, and nothing proves who sent it.** Messages are not
  encrypted. Do not send passwords, keys or payment details. Tell people this before they share a
  contact card.
- **Treat what arrives as hostile.** Check its size and format, and ask the person before you save or
  open it.
- **People will hear it.** There is no silent mode. Let the person start it, and show that it is on.
- **You cannot choose who answers.** The link connects to any nearby device that runs Cyrinx with matching
  formats, which may belong to another app. Show the person what arrived, and let them decide.
- **Test on your own devices.** The results above come from one Mac and two Android phones on one desk, in
  one room. Moving devices, noisy rooms and other rooms have not been tested with real sound.

## Try it without sound

On a Mac with Swift 6:

```sh
git clone https://github.com/dweekly/cyrinx.git && cd cyrinx
swift run -c release cyrinx-example-add-to-your-app
```

Two devices inside one program swap contact cards through memory. It prints something like:

```text
A: connected
B: connected
B: received 94 bytes
A: my card arrived
A: received 91 bytes
B: my card arrived
Both cards arrived after 71 seconds of sound.
```

Those 71 seconds are the sound the two devices would have played and listened to; the number changes
from run to run. The program itself finishes in seconds.

## Mac

The pieces below are shortened. [`main.swift`](../Examples/AddToYourApp/main.swift) has all of them working
together, with timeouts and errors handled. It leaves asking for the microphone to macOS; the chat app
shows how to [ask first](../Apps/Chat/apple/Shared/ChatAppSession.swift).

**1. Add the package.** You need Swift 6. The live link is not in version 2.0, so point at `main`. For
anything you ship, replace `branch: "main"` with `revision:` and a commit you have tested.

```swift
// Package.swift
.package(url: "https://github.com/dweekly/cyrinx.git", branch: "main")
// in your target's dependencies
.product(name: "Cyrinx", package: "cyrinx"),
.product(name: "CCyrinx", package: "cyrinx"),
```

**2. Copy [`SoundLink.swift`](../Examples/AddToYourApp/SoundLink.swift) into your app's target.** It wraps
the C code in one small class. It is an example to change, not a supported interface.

**3. Ask for the microphone.** Add `NSMicrophoneUsageDescription` to `Info.plist`. A sandboxed app also
needs the `com.apple.security.device.audio-input` entitlement. Before you start, call
`AVCaptureDevice.requestAccess(for: .audio)` and go on only if the person agrees.

**4. Start the sound and the link.** The speaker and microphone must run at 48,000 samples a second;
`plan` throws an error that says why when they cannot.

```swift
import Cyrinx

let route = try LiveLinkAudioIO.plan(speakers: .both, capture: .automatic)
let link = try SoundLink(
    sendProfile: 12, receiveProfile: 14, microphones: route.captureChannels.count)
let audio = try LiveLinkAudioIO(link: link.handle, route: route)
try audio.start()
try link.start()
```

Keep `link` and `audio` as properties of one object that lives as long as the exchange. `audio` does not
keep `link` alive, and the app can crash if `link` goes away first.

The numbers name signal formats, called profiles. 12 is meant for a laptop's speakers and 14 for a
phone's. A Mac sends 12 and a phone sends 14, so on a phone swap the two numbers. `SoundLink` listens for
both, whichever way round they are.

**5. Call `update` about 100 times a second** from one background thread or serial queue. Make every other
call on `link` from there too, and go back to the main thread to change what is on screen.

```swift
for event in link.update() {
    switch event {
    case .connected:
        if !cardSent {  // once only: the next connection may be to somebody else
            cardSent = true
            try link.send(myCard)
        }
    case .received(let bytes): askWhetherToSave(bytes)
    case .delivered: showTick()
    case .notDelivered(_, let mayHaveArrived): offerToRetry(mayHaveArrived)
    case .disconnected: showSearching()
    case .eventsLost, .failed, .problem: showProblem()
    }
}
```

`cardSent` must outlast the connection, so keep it beside `link`. `connected` can come again after a lost
connection, perhaps with a different device, so send again only when the person asks for it.

A message ends in one of three ways:

- **Confirmed** (`delivered`): a confirmation came back that the other device has the whole message. That
  does not say that its app saved it or that anybody saw it. Confirmations are not protected against fakes.
- **Not delivered** (`mayHaveArrived` is false): it was refused, not sent in full, or the other device
  reported that part of it is missing.
- **Unknown** (`mayHaveArrived` is true): it may have arrived without a confirmation. Sending it again could
  deliver it twice, so put an identifier in your messages if that would matter.

After `eventsLost`, the result of a message may never come. Treat it as unknown.

**6. Finish in this order,** calling `update` all the while:

1. `link.disconnect()`, then wait until `link.isConnected` is false, for at most about 75 seconds. The link
   first tries to send any confirmation that the other device is waiting for. If you stop at once, that
   device may never learn that its message arrived.
2. `link.stop()`, then wait until `link.isStopped`, for at most about 10 seconds.
3. `audio.stop()`, and only then let go of `link`.

Do not send anything new while finishing.

### Try it with a phone

`--play-sound` runs the example with the Mac's real speaker and microphone. macOS asks to let the terminal
use the microphone. This mode has been compiled but not yet run with sound.

The other end can be the project's test app on an Android phone. Install its debug build as
[Apps/HIL/android/README.md](../Apps/HIL/android/README.md) says, allow the microphone, keep the phone unlocked with the
app on screen, and start it at about the same time:

```sh
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id card-1 \
    --ei seconds 240 --es send_text "'hello from the phone'" --ei channels 2
```

The Mac's side worked when it prints both `received` and `my card arrived`. That does not show that the phone
heard the Mac's last confirmation. For that, look in the phone's `card-1.summary.json` for
`outbound_outcome` with the value `receipt-confirmed`. `send_text` matters: without it the phone sends nothing, and the Mac waits until it
gives up.

## Android

The Android library runs in this project's own apps, and these steps build it into yours. There is no short
class to copy yet, as there is for the Mac, so you will work from the sample chat app's code. A simpler class
for both is being written.

**1. Install the tools.** There is no package to download, so your build compiles the library from this
repository. You need Android SDK platform 37, NDK 27.2.12479018 and CMake 4.1.2 from Android Studio's SDK
Manager, and Java 17. A new app made with these steps built on 2026-12-24 with Gradle 9.4.1; it was not run
on a phone.

**2. Bring in the repository,** for example as a Git submodule at `third_party/cyrinx`, and include its
audio library. Add the lines below to the blocks your files already have:

```kotlin
// settings.gradle.kts
include(":cyrinx-audio")
project(":cyrinx-audio").projectDir = file("third_party/cyrinx/Apps/HIL/android/cyrinx-audio")

// build.gradle.kts at the top of your project
plugins {
    id("com.android.library") version "9.2.1" apply false // the version your app plugin uses
}

// your app's build.gradle.kts, with minSdk 28 or higher
dependencies {
    implementation(project(":cyrinx-audio"))
}
```

This repository is tested with Android plugin 9.2.1. The library needs version 9 or newer, which compiles
Kotlin without a separate plugin.

**3. Ask for the microphone** at run time. The library adds `RECORD_AUDIO` and `MODIFY_AUDIO_SETTINGS` to
your app's permissions; the person must still allow the microphone.

**4. Follow the sample chat app.**
[`LiveLinkPort.kt`](../Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LiveLinkPort.kt) opens
the microphone, speaker and link, and
[`LiveChatTransportClient.kt`](../Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LiveChatTransportClient.kt)
runs it: which thread does what, how messages are collected, and how each one ends. It sends format 14 and
listens for 12, which a Mac sends, and 14, which another phone sends. The rules above about sending once
and the three ways a message can end apply here too. To finish, call
`disconnect` on the `LiveLink`, keep calling `service` until the connection is reported closed, for at most
about 75 seconds, then call `stop`, wait for the link to stop, and call `shutdown`.

One gap to know about: if the app falls far behind and events are lost, a received message can be lost with
them.

Keep the app on screen while it runs: in one test, Android stopped the sample app when the phone locked.

## iPhone, and turning bytes into sound yourself

The codec is in version 2.0 for iOS 17 and newer: it turns bytes into sound samples and a recording back
into bytes. An earlier Swift version of the decoder was
[measured on an iPhone](IOS_HIL.md); the released one has not been. If you use the
codec alone, your app must play and record the sound, find the other device and send again what was lost.
Start with
[Using the library](../README.md#using-the-library-swiftpm). For devices apart on a desk use
[`BatchPHY`](BATCH_PHY.md#desk-profiles) from `main`.

The same `LiveLinkAudioIO` that plays and records on a Mac now also has an iPhone version on `main`. It
has never run on an iPhone. Connections and receipts were tested with generated sound; in the iOS simulator
the audio code ran with nobody at the other end. So treat it as something to try, not to ship. Even
`plan` takes over your app's audio settings and can stop other apps' sound:
[what it changes and what your app must do](APPLE_AUDIO.md#ios).

## C, on any other system

[`cyrinx_link.h`](../Sources/CCyrinx/include/cyrinx/cyrinx_link.h) is the whole link, with no audio code
in it. It needs C11 and lock-free 32- and 64-bit atomics. `SoundLink.swift` shows every call you need. Your code supplies microphone samples with
`cyrinx_link_push_capture`, plays the single-channel samples that `cyrinx_link_render` writes, and calls `cyrinx_link_service` from
one other thread. Compile the `.c` files in `Sources/CCyrinx` and `Sources/CCyrinx/kissfft` with
`kiss_fft_scalar=double` defined, and link the maths library. The
[Android build file](../Apps/HIL/android/cyrinx-audio/src/main/cpp/CMakeLists.txt) is a working example.

## When it does not work

- **Nothing connects.** Check that the volume is up and that the devices are still, close and not facing
  away from each other. Check that each device listens for the format the other sends. Two devices of
  the same kind must also listen for the one they send themselves: the Android library does that only when
  `secondRxProfile` is set.
- **It connects but messages are not confirmed.** Try a shorter message, and move the devices closer.
- **`plan` throws on a Mac.** Set the input and output to 48,000 Hz in Audio MIDI Setup, or choose the
  built-in devices.
- **Still stuck.** [LIVE_LINK.md](LIVE_LINK.md) explains the link in depth, lists its limits and says what
  has and has not been shown.

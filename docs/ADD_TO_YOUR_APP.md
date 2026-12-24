# Add Cyrinx to your app

## In plain English

This guide shows how to let two copies of your app find each other and swap short messages, such as a
contact card, using only their speakers and microphones. The Swift code to copy is one file, and it comes
with a silent program that you can run first.

It is a preview. The part that finds devices and confirms messages is on `main`, not in a release, and
can still change. Expect to wait. In [timed tests on one desk](research/cold-start-matrix-2026-12-02.md),
a Mac and a phone swapped a short text each way, with both confirmed, within 90 seconds in 15 of 20 tries.
Two phones, with their formats set by hand, managed it in 8 of 10. A confirmation typically came about 70
seconds after the start.

## Will it do what you need?

| Your app runs on | What you can add today |
|---|---|
| Mac, macOS 13 or newer | Finding a device, connecting, messages and receipts, with real sound |
| Android 9 or newer | The same, by building this repository's library with your app. Only a Pixel 7a and a Moto G, on Android 16 and 17, have been tried |
| iPhone, iOS 17 or newer | Turning bytes into sound samples and back. Playing, recording, connecting and receipts are not ready |
| Another system with a C11 compiler, threads and lock-free 64-bit atomics | The same C code, if you supply the playing and recording |

A Mac and an Android phone can talk to each other. With the settings below, two Macs or two Android
phones cannot, because each kind of device sends in one format and listens for the other. A change that
would let a device listen for both is [being worked on](https://github.com/dweekly/cyrinx/pull/277).
Two Macs have never been tried.

The shortest time a message can take to play, once connected. These are calculated from the formats: the
short announcement that goes first, then the message. Waiting for turns, repeats and confirmation come on
top.

| | Mac to phone | Phone to Mac |
|---|---|---|
| Up to 2,700 bytes: a contact card, a link, a paragraph | 8 seconds | 8 seconds |
| 32 KiB: a small, heavily compressed picture | 20 seconds | 59 seconds |

The files you copy below limit a message to 4,096 bytes. For a picture, raise the limit on **both** devices:
`maxMessageBytes` in Swift and `CHAT_MAX_MESSAGE_BYTES` in Kotlin, up to 65,536. How reliably messages
that long arrive has not been measured on the current version.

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
together, with timeouts and errors handled.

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
phone's. The other device must use them the other way round.

**5. Call `update` about 100 times a second** from one background thread or serial queue. Make every other
call on `link` from there too, and go back to the main thread to change what is on screen.

```swift
for event in try link.update() {
    switch event {
    case .connected: try link.send(myCard)
    case .received(let bytes): askWhetherToSave(bytes)
    case .delivered: showTick()
    case .notDelivered(_, let mayHaveArrived): offerToRetry(mayHaveArrived)
    case .disconnected: showSearching()
    case .eventsLost, .failed: showProblem()
    }
}
```

A message ends in one of three ways:

- **Confirmed** (`delivered`): the other device has the whole message. That does not say that its app saved
  it or that anybody saw it.
- **Not delivered** (`mayHaveArrived` is false): it was refused, or it was not sent in full.
- **Unknown** (`mayHaveArrived` is true): it may have arrived without a confirmation. Sending it again could
  deliver it twice, so put an identifier in your messages if that would matter.

`connected` can come again after a lost connection, perhaps with a different device. Do not send the same
card again without asking.

**6. Finish in this order,** calling `update` all the while:

1. `link.disconnect()`, then wait for `disconnected`. This sends any confirmation the other device is still
   waiting for. If you stop at once, that device may never learn that its message arrived.
2. `link.stop()`, then wait until `link.isStopped`. Give up after about 10 seconds.
3. `audio.stop()`, and only then let go of `link`.

### Try it with a phone

`--play-sound` runs the example with the Mac's real speaker and microphone. macOS asks to let the terminal
use the microphone. This mode has been compiled but not yet run with sound.

The other end can be the project's test app on an Android phone. Install its debug build as
[Apps/HIL/android/README.md](../Apps/HIL/android/README.md) says, allow the microphone, keep the phone unlocked with the
app on screen, and start it at about the same time:

```sh
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id card-1 \
    --ei seconds 240 --es send_text "'hello from the phone'" --ei channels 2 --ei linger_ms 45000
```

It worked when the Mac prints both `received` and `my card arrived`. `send_text` matters: without it the
phone sends nothing, and the Mac waits until it gives up.

## Android

There is no downloadable package yet, so your build compiles the library from this repository. You need
Android SDK platform 37, NDK 27.2.12479018 and CMake 4.1.2, which Android Studio's SDK Manager can install.
A new app made with these steps built on 2026-12-24 with Gradle 9.4.1; that app was not run on a phone.

**1. Bring in the repository,** for example as a Git submodule at `third_party/cyrinx`, and include its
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

This repository is tested with Android plugin 9.2.1.

**2. Ask for the microphone** at run time. The library adds `RECORD_AUDIO` and `MODIFY_AUDIO_SETTINGS` to
your app's permissions; the person must still allow the microphone.

**3. Copy two files from the sample chat app:**
[`LiveLinkPort.kt`](../Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LiveLinkPort.kt) and
[`LinkPort.kt`](../Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LinkPort.kt).
Keep their package name, or change it in both. `open` starts the microphone and speaker; it sends format
14 and listens for 12, to match a Mac.

**4. Run the link on one background thread:**

```kotlin
import android.os.SystemClock
import com.dweekly.cyrinx.chat.app.live.LinkCodes
import com.dweekly.cyrinx.chat.app.live.LinkSendResult
import com.dweekly.cyrinx.chat.app.live.LiveLinkPort

val link = LiveLinkPort.open(context)
try {
    check(link.start())
    while (running) {
        link.service()
        while (true) {
            val event = link.pollEvent() ?: break
            val ended = event.kind == LinkCodes.EVENT_TRANSFER && event.state == LinkCodes.TRANSFER_TERMINAL
            when {
                event.kind == LinkCodes.EVENT_CONNECTION && event.state == LinkCodes.CONNECTION_ACTIVE ->
                    if (link.send(myCard) !is LinkSendResult.Accepted) offerToRetry(mayHaveArrived = false)
                event.kind == LinkCodes.EVENT_COMMAND_REJECTED -> offerToRetry(mayHaveArrived = false)
                event.kind == LinkCodes.EVENT_EVENTS_LOST -> showProblem()
                ended && event.outcome == LinkCodes.OUTCOME_RECEIVED ->
                    link.claim(event.transfer)?.let { askWhetherToSave(it) }
                ended && event.outcome == LinkCodes.OUTCOME_RECEIPT_CONFIRMED -> showTick()
                ended && event.direction == LinkCodes.DIRECTION_OUTBOUND ->
                    offerToRetry(mayHaveArrived = event.outcome == LinkCodes.OUTCOME_UNCONFIRMED)
            }
        }
        Thread.sleep(10)
    }
    link.stop()
    val giveUpAt = SystemClock.elapsedRealtime() + 10_000
    while (SystemClock.elapsedRealtime() < giveUpAt &&
        link.lifecycle() != LinkCodes.LIFECYCLE_STOPPED && link.lifecycle() != LinkCodes.LIFECYCLE_FAILED
    ) {
        link.service()
        Thread.sleep(10)
    }
} finally {
    link.shutdown() // stops the sound and frees the microphone
}
```

`running`, `myCard` and the functions about cards, ticks, retries and problems are yours to write. The
three ways a message can end, and the advice about sending twice, are the same as on a Mac.

**5. Know these limits of the Android library today:**

- It has no polite way to hang up yet. After the exchange is finished, leave `running` on for about 45
  seconds, so that the other device gets its last confirmation. The timed tests did the same.
- If the app falls far behind and events are lost, a received message can be lost with them.
- `open` asks for two microphones and fails if the phone cannot supply them. `open(context, channels = 1)`
  uses one, and has not been tested as thoroughly.
- `shutdown` waits up to 5 seconds for each sound thread. If one is stuck for longer, it can still be using
  the link when it is freed, and the app can crash.

Keep the app on screen while it runs: in one test, Android stopped the sample app when the phone locked.

## iPhone, and turning bytes into sound yourself

The codec is in version 2.0 for iOS 17 and newer: it turns bytes into sound samples and a recording back
into bytes. An earlier Swift version of the decoder was
[measured on an iPhone](IOS_HIL.md); the released one has not been. Your app plays, records, retries and finds the other device. Start with
[Using the library](../README.md#using-the-library-swiftpm). For devices apart on a desk use
[`BatchPHY`](BATCH_PHY.md#desk-profiles) from `main`.

## C, on any other system

[`cyrinx_link.h`](../Sources/CCyrinx/include/cyrinx/cyrinx_link.h) is the whole link, with no audio code
in it. It needs C11 and lock-free 32- and 64-bit atomics. `SoundLink.swift` shows every call you need. Your code supplies microphone samples with
`cyrinx_link_push_capture`, plays the single-channel samples that `cyrinx_link_render` writes, and calls `cyrinx_link_service` from
one other thread. Compile the `.c` files in `Sources/CCyrinx` and `Sources/CCyrinx/kissfft` with
`kiss_fft_scalar=double` defined, and link the maths library. The
[Android build file](../Apps/HIL/android/cyrinx-audio/src/main/cpp/CMakeLists.txt) is a working example.

## When it does not work

- **Nothing connects.** Check that each device listens for what the other sends, that the volume is up,
  and that the devices are still, close and not facing away from each other.
- **It connects but messages are not confirmed.** Try a shorter message, and move the devices closer.
- **`plan` throws on a Mac.** Set the input and output to 48,000 Hz in Audio MIDI Setup, or choose the
  built-in devices.
- **Still stuck.** [LIVE_LINK.md](LIVE_LINK.md) explains the link in depth, lists its limits and says what
  has and has not been shown.

# Add Cyrinx to your app

## In plain English

This guide shows how to let two copies of your app find each other and swap short messages, such as a
contact card, using only their speakers and microphones. The code to copy is about 130 lines of Swift
and comes with a silent program that you can run first.

It is a preview. The part that finds devices and confirms messages is on `main`, not in a release, and
can still change. Expect to wait: in [timed tests on one desk](research/cold-start-matrix-2026-12-02.md),
23 of 30 attempts swapped and confirmed a short text within 90 seconds, and the typical wait was about
70 seconds.

## Will it do what you need?

| Your app runs on | What you can add today |
|---|---|
| Mac | Finding a device, connecting, messages and receipts, with real sound |
| Android 9 or newer | The same, by including this repository in your build. There is no package to download |
| iPhone | Turning bytes into sound samples and back. Playing, recording, connecting and receipts are not ready |
| Anything else that compiles C | The same C code, if you supply the playing and recording |

A Mac and an Android phone can talk to each other. With the settings below, two Macs or two Android
phones cannot, because each kind of device sends in one format and listens for the other. A change that
fixes this is [in progress](https://github.com/dweekly/cyrinx/pull/277).

How long a message takes to play, calculated from the formats and leaving out connecting, waiting for
turns and confirmation:

| | Mac to phone | Phone to Mac |
|---|---|---|
| Up to 2,700 bytes: a contact card, a link, a paragraph | 4 seconds | 4 seconds |
| 32 KB: a small, heavily compressed picture | about 17 seconds | about 55 seconds |

The files you copy below limit a message to 4,096 bytes. For pictures, raise `max_message_bytes` on both
devices.

## Before you ship it

- **Anyone in earshot can receive what you send, and nothing proves who sent it.** Messages are not
  encrypted. Do not send passwords, keys or payment details. Tell people this before they share a
  contact card.
- **Treat what arrives as hostile.** Check its size and format, and ask the person before you save or
  open it.
- **People will hear it.** There is no silent mode. Let the person start it, and show that it is on.
- **Test on your own devices.** The results above come from one Mac and two Android phones on one desk.
  Moving devices and noisy rooms have not been tested with real sound.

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
B: received 76 bytes
A: my card arrived
A: received 74 bytes
B: my card arrived
Both cards arrived after 71 seconds of sound.
```

Those 71 seconds are the sound the two devices would have played and listened to; the number changes
from run to run. The program itself finishes in seconds.

## Mac

**1. Add the package.** The live link is not in version 2.0, so point at `main`. For anything you ship,
replace `branch: "main"` with `revision:` and a commit you have tested.

```swift
// Package.swift
.package(url: "https://github.com/dweekly/cyrinx.git", branch: "main")
// in your target's dependencies
.product(name: "Cyrinx", package: "cyrinx"),
.product(name: "CCyrinx", package: "cyrinx"),
```

**2. Copy [`SoundLink.swift`](../Examples/AddToYourApp/SoundLink.swift) into your app.** It wraps the C
code in one small class. It is an example to change, not a supported interface.

**3. Ask for the microphone.** Add `NSMicrophoneUsageDescription` to `Info.plist`. A sandboxed app also
needs the `com.apple.security.device.audio-input` entitlement. Get the person's permission before you
start.

**4. Start the sound and the link.** The speaker and microphone must run at 48,000 samples a second;
`plan` throws an error that says why when they cannot.

```swift
let route = try LiveLinkAudioIO.plan(speakers: .both, capture: .automatic)
let link = try SoundLink(
    sendProfile: 12, receiveProfile: 14, microphones: route.captureChannels.count)
let audio = try LiveLinkAudioIO(link: link.handle, route: route)
try audio.start()
try link.start()
```

The numbers name signal formats, called profiles. 12 is meant for a laptop's speakers and 14 for a
phone's. The other device must use them the other way round.

**5. Call `update` about 100 times a second** from one background thread, and act on what it returns:

```swift
for event in try link.update() {
    switch event {
    case .connected: try link.send(myCard)
    case .received(let bytes): askWhetherToSave(bytes)
    case .delivered: showTick()
    case .notDelivered(_, let mayHaveArrived): offerToRetry(mayHaveArrived)
    case .disconnected, .stopped: break
    }
}
```

`delivered` means that the other device confirmed that it has the whole message. When `mayHaveArrived`
is true, only the confirmation may be missing. Put an identifier in your messages if receiving one
twice would matter.

**6. Stop in this order:** call `link.stop()`, keep calling `update` until it returns `.stopped` (give up
after about 10 seconds), call `audio.stop()`, and only then let go of `link`.

[`main.swift`](../Examples/AddToYourApp/main.swift) has all of this in one place. With `--play-sound` it
uses the Mac's real speaker and microphone.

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
import com.dweekly.cyrinx.chat.app.live.LinkCodes
import com.dweekly.cyrinx.chat.app.live.LiveLinkPort

val link = LiveLinkPort.open(context)
link.start()
while (running) {
    link.service()
    while (true) {
        val event = link.pollEvent() ?: break
        val ended = event.kind == LinkCodes.EVENT_TRANSFER && event.state == LinkCodes.TRANSFER_TERMINAL
        when {
            event.kind == LinkCodes.EVENT_CONNECTION && event.state == LinkCodes.CONNECTION_ACTIVE ->
                link.send(myCard)
            ended && event.outcome == LinkCodes.OUTCOME_RECEIVED ->
                link.claim(event.transfer)?.let { askWhetherToSave(it) }
            ended && event.outcome == LinkCodes.OUTCOME_RECEIPT_CONFIRMED -> showTick()
            ended && event.direction == LinkCodes.DIRECTION_OUTBOUND ->
                offerToRetry(mayHaveArrived = event.outcome == LinkCodes.OUTCOME_UNCONFIRMED)
        }
    }
    Thread.sleep(10)
}
```

`running`, `myCard` and the last three functions are yours to write. `send` can also answer that the link is
busy or refuses the message, so check what it returns.

**5. Stop on the same thread:** call `link.stop()`, keep calling `service` until `link.lifecycle()` is
`LinkCodes.LIFECYCLE_STOPPED` (give up after about 10 seconds), then call `link.shutdown()`.

Keep the app on screen while it runs: in one test, Android stopped the sample app when the phone locked.

## iPhone, and turning bytes into sound yourself

The codec works on an iPhone and is in version 2.0: it turns bytes into sound samples and a recording back
into bytes. Your app plays, records, retries and finds the other device. Start with
[Using the library](../README.md#using-the-library-swiftpm). For devices apart on a desk use
[`BatchPHY`](BATCH_PHY.md#desk-profiles) from `main`.

## C, on any other system

[`cyrinx_link.h`](../Sources/CCyrinx/include/cyrinx/cyrinx_link.h) is the whole link, with no audio code
in it. `SoundLink.swift` shows every call you need. Your code supplies microphone samples with
`cyrinx_link_push_capture`, plays what `cyrinx_link_render` returns, and calls `cyrinx_link_service` from
one other thread. Compile the `.c` files in `Sources/CCyrinx` and `Sources/CCyrinx/kissfft` with
`kiss_fft_scalar=double` defined.

## When it does not work

- **Nothing connects.** Check that each device listens for what the other sends, that the volume is up,
  and that the devices are still, close and not facing away from each other.
- **It connects but messages are not confirmed.** Try a shorter message, and move the devices closer.
- **`plan` throws on a Mac.** Set the input and output to 48,000 Hz in Audio MIDI Setup, or choose the
  built-in devices.
- **Still stuck.** [LIVE_LINK.md](LIVE_LINK.md) explains the link in depth, lists its limits and says what
  has and has not been shown.

# Add Cyrinx to your app

## In plain English

This guide shows how to let two copies of your app find each other and swap short messages, such as a contact
card, using only their speakers and microphones. A small library, `SoundMessenger`, does the work on a Mac and
on Android. You can run it silently first, without a second device.

It is a preview. The library is in the test version `3.0.0-beta.1` and can still change. On 2026-12-25 it ran with
real sound for the first time: a small app made from an earlier version of this guide [swapped cards between
two Android phones](research/message-library-garage-2026-12-25.md) in one garage. All 6 swaps
worked, and so did 8 runs with other messages. Nobody has tried it on a Mac with real sound, in another room, or with phones that move. The parts below it have
linked a Mac with a phone, using an older and much slower control sound: [in 15 of 20
tries](research/cold-start-matrix-2026-12-02.md) a short text went each way, confirmed, within 90 seconds.
Where a number here is simulated, it says so.

## Will it do what you need?

| Your app runs on | What you can add today |
|---|---|
| Mac, macOS 13 or newer | Finding a device, connecting, messages and receipts. With real sound, the parts below the library did this with an older, slower control sound |
| Android 9 or newer | The same, by building this repository's libraries with your app. Tried with real sound between a Pixel 7a (Android 17) and a Moto G (Android 16) |
| iPhone, iOS 17 or newer | Turning bytes into sound samples and back. Code for playing, recording, connecting and receipts is there, but it has only run in simulation, never on an iPhone |
| Another system with a C11 compiler, threads and lock-free 32- and 64-bit atomics | The same C code, if you supply the playing and recording |

A Mac can talk to an Android phone, and two Android phones can talk to each other. Two Macs can in simulation,
but have never been tried with real sound. You do not choose signal formats: the library does. If you copied
`SoundLink.swift` from an earlier version of this guide, the library replaces it.

**It is not instant.** With this guide's app, two phones in one garage had swapped cards 8 to 17 seconds after the
second person's tap. Once connected, a short text took about 3 seconds, and 5,000 bytes 8 seconds from one phone and
13 to 27 from the other. Other rooms may be slower, so let people see that your app is still trying.
[All the times](#how-long-a-message-takes) are further down.

## Before you ship it

- **Anyone in earshot can receive what you send, and nothing proves who sent it.** Messages are not encrypted.
  Do not send passwords, keys or payment details. Tell people this before they share a contact card.
- **Treat what arrives as hostile.** Check its size and format, and ask the person before you save or open it.
- **People will hear it.** There is no silent mode. Let the person start it, and show that it is on.
- **You cannot choose who answers.** The library connects to any nearby device that uses Cyrinx with the same
  settings, as every app with `SoundMessenger` does, so it may belong to another app. Start your messages with
  a mark of your own. Show the person what arrived, and let them decide.
- **Test on your own devices.** The real-sound results above come from one Mac and two Android phones, in one
  room. Moving devices, noisy rooms and other rooms have not been tested with real sound.

## Try it without sound

On a Mac with Swift 6:

```sh
git clone --branch v3.0.0-beta.1 https://github.com/dweekly/cyrinx.git && cd cyrinx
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

The order changes from run to run. This program has not been timed with real sound. [How long a message
takes](#how-long-a-message-takes) has the times of an Android app that did the same.

## Mac

[`main.swift`](../Examples/AddToYourApp/main.swift) is the whole program that you just ran, in about 120
lines.

**1. Add the package.** You need Swift 6 and macOS 13 or newer. The library came after version 2.0, so
ask for the test version by its exact number. The next one may change calls or sounds.

In Xcode, choose File, then Add Package Dependencies, enter `https://github.com/dweekly/cyrinx.git`, choose
Exact Version, `3.0.0-beta.1`, and add `CyrinxMessaging` to your app. In a `Package.swift`:

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyApp",
    platforms: [.macOS(.v13)],  // without this line it does not build
    dependencies: [
        .package(url: "https://github.com/dweekly/cyrinx.git", exact: "3.0.0-beta.1")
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

let mark = Data("MYAPP1 ".utf8)  // your own: every card begins with it

func swapCards(_ messenger: SoundMessenger, myCard: Data) async throws {
    var partner: SoundMessenger.Connection?  // the one connection that this swap belongs to
    var delivered = false
    var received = false
    try await messenger.start()
    for await event in messenger.events {
        switch event {
        case .connected(let connection) where partner == nil:
            partner = connection
            do {
                try await messenger.send(myCard, on: connection)
            } catch SoundMessenger.SendError.notConnected {
                // The connection has ended already. Read on: what the device sent can still arrive.
            }
        case .received(let message, let connection) where connection == partner:
            guard message.starts(with: mark) else { break }  // not from your app
            print("Received \(message.count) bytes")  // check the rest, then ask the person
            received = true
            if delivered { await messenger.stop() }  // both cards are across
        case .sent(_, let outcome):
            print("My card: \(outcome)")
            delivered = outcome == .delivered
            if received || !delivered { await messenger.stop() }
        case .disconnected(let connection) where connection == partner:
            await messenger.stop()  // the next device may be somebody else's: let the person decide
        case .failed(let failure):
            print("Stopped by itself: \(failure)")
        default: break
        }
    }
}
```

The swap goes on until both cards are across, the other device leaves or somebody stops it. So give the person a
Stop button, and set a time limit, as the [example program](../Examples/AddToYourApp/main.swift) does. In an app with a
window, keep the messenger where that button can reach it, and run the swap in a `Task`.
A command-line program would end before the `Task` does: write `try await swapCards(...)` there instead.

```swift
let messenger = SoundMessenger()  // real sound
let card = mark + Data("Sam Example, sam@example.com".utf8)
Task {
    do { try await swapCards(messenger, myCard: card) } catch { print(error.localizedDescription) }
    await messenger.stop()  // also after an error; does nothing if it has stopped already
}
```

The loop ends when the messenger has stopped: after the swap, by your button, by itself, or because the other device
left.

**4. Look at how each message ended.** Every message that `send` accepts gets exactly one outcome:

- `delivered`: the other device confirmed that it accepted the whole message. That does not say that its app saved
  it or that anybody saw it, and a confirmation can be faked.
- `notDelivered`: delivery failed, as far as this device can tell. You can send it again, but if the connection
  has ended, the next one may be with somebody else.
- `unconfirmed`: it may have arrived. Sending it again could deliver it twice, so put an identifier in your
  messages if that would matter.
- `cancelled`: it was given up before any of it was played.

**5. Stop with `await messenger.stop()`.** It first tries to send a confirmation that the other device may still
be waiting for, so it can take up to about 40 seconds. Quitting without it can leave that device not knowing
that its message arrived. A messenger runs once: make a new one to start again.

[MESSAGING.md](MESSAGING.md) has the limits, the errors and the finer rules.

### Try it with a phone

This runs the example with the Mac's real speaker and microphone. macOS asks to let the terminal use the
microphone. It has been compiled but not yet run with sound:

```sh
swift run -c release cyrinx-example-add-to-your-app --play-sound
```

The other end can be the project's test app on an Android phone. You need `adb` from the Android SDK, and a phone
with USB debugging allowed for this Mac. Install its debug build as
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

`send_text` matters: without it the phone sends nothing, and the Mac says that the swap was not completed.

## Android

**1. Install the tools.** There is no package to download, so your build compiles the libraries from this
repository. You need Android SDK platform 37, NDK 27.2.12479018 and CMake 4.1.2 from Android Studio's SDK
Manager, and Java 17 or 21.

**2. Bring in the repository,** for example as a Git submodule at `third_party/cyrinx`:

```sh
git submodule add https://github.com/dweekly/cyrinx.git third_party/cyrinx
git -C third_party/cyrinx checkout v3.0.0-beta.1
```

Use the same version on both devices: others may not understand each other.

Then include its two libraries. These are the complete files of a small new app. This repository's checks build that
app from this page. In an app that you already have, add the lines that name `cyrinx` to your own files, and the
`com.android.library` line.

```kotlin
// settings.gradle.kts
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "CardSwap"
include(":app")

include(":cyrinx-audio", ":cyrinx-messaging")
project(":cyrinx-audio").projectDir = file("third_party/cyrinx/Apps/HIL/android/cyrinx-audio")
project(":cyrinx-messaging").projectDir = file("third_party/cyrinx/Apps/HIL/android/cyrinx-messaging")
```

```kotlin
// build.gradle.kts, at the top of the project
plugins {
    id("com.android.application") version "9.2.1" apply false
    id("com.android.library") version "9.2.1" apply false // the same version as the line above
}
```

```kotlin
// app/build.gradle.kts
plugins {
    id("com.android.application")
}

android {
    namespace = "com.example.cardswap"
    compileSdk = 37

    defaultConfig {
        applicationId = "com.example.cardswap"
        minSdk = 28
        targetSdk = 37
        versionCode = 1
        versionName = "1"
    }
}

dependencies {
    implementation(project(":cyrinx-messaging"))
}
```

`app/src/main/AndroidManifest.xml`, with the screen of step 5:

```xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application android:label="Card swap">
        <activity android:name=".SwapActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
```

The Kotlin code of steps 4 and 5 goes in `app/src/main/java/com/example/cardswap/`. Begin each file with
`package com.example.cardswap`.

This repository is tested with Android plugin 9.2.1 and Gradle 9.4.1; start with those if a build fails. Android
Studio adds the Gradle wrapper to a new project. Without it, copy `gradlew`, `gradlew.bat` and the folder
`gradle/wrapper` from `Apps/HIL/android`, and build with `./gradlew :app:assembleDebug`. In an app that you already
have, keep `minSdk` at 28 or higher, and an Android plugin of version 9 or newer, which compiles Kotlin without a
separate plugin. The phone must be able to record two channels at 48,000 Hz and play at 48,000 Hz. `start` throws
`SOUND_UNAVAILABLE` when it can't. In the trial app, the library added about 1.8 MB for each type of processor.

Android Studio knows where the SDK is. To build from a terminal, set `ANDROID_HOME` to it, or write
`sdk.dir=` and its path in `local.properties`. The first build prints CMake deprecation warnings and says that
it cannot strip `libcyrinx_audio.so`; both are harmless.

**3. Ask for the microphone** at run time, before you start. The library adds `RECORD_AUDIO` and
`MODIFY_AUDIO_SETTINGS` to your app's permissions; the person must still allow the microphone.

**4. Start, and read the events.**

```kotlin
import com.dweekly.cyrinx.messaging.SoundMessenger
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

const val MARK = "MYAPP1 " // your own: every card begins with it

/** How a swap ended: whether a phone was [found], the [card] that arrived, and what became of [mine], if sent. */
class Swap(
    val found: Boolean,
    val card: ByteArray?,
    val mine: SoundMessenger.Outcome?,
    val failure: SoundMessenger.Failure?,
)

/**
 * Swaps cards with the first device that connects, and stops the messenger. After two minutes it stops in any
 * case, which can take 40 seconds more. [tell] is given what to show the person meanwhile.
 */
suspend fun swapCards(messenger: SoundMessenger, myCard: ByteArray, tell: (String) -> Unit): Swap =
    coroutineScope {
        var partner: SoundMessenger.Connection? = null // the one connection that this swap belongs to
        var card: ByteArray? = null
        var mine: SoundMessenger.Outcome? = null
        var failure: SoundMessenger.Failure? = null
        val limit = launch {
            delay(120_000)
            tell("Time is up. Stopping.")
            messenger.stop() // the events that are left still arrive below
        }
        try {
            messenger.start()
            messenger.events.collect { event ->
                when (event) {
                    is SoundMessenger.Event.Connected -> if (partner == null) {
                        partner = event.connection
                        tell("Connected. Swapping cards.")
                        try {
                            messenger.send(myCard, event.connection)
                        } catch (e: SoundMessenger.SendException) {
                            // The connection has ended already. Read on: what the device sent can still arrive.
                            if (e.reason != SoundMessenger.SendException.Reason.NOT_CONNECTED) throw e
                        }
                    }
                    is SoundMessenger.Event.Received -> if (event.from == partner && isCard(event.message)) {
                        card = event.message
                        if (mine == SoundMessenger.Outcome.Delivered) messenger.stop() // both are across
                    }
                    is SoundMessenger.Event.Sent -> {
                        mine = event.outcome
                        if (card != null || mine != SoundMessenger.Outcome.Delivered) messenger.stop()
                    }
                    // The next device may be somebody else's: let the person decide.
                    is SoundMessenger.Event.Disconnected -> if (event.connection == partner) messenger.stop()
                    is SoundMessenger.Event.Failed -> failure = event.failure
                    else -> {}
                }
            }
        } finally {
            limit.cancel()
            messenger.stop() // also after an error or when cancelled; does nothing if it has stopped already
        }
        Swap(partner != null, card, mine, failure)
    }

/** Whether a message begins as your app's do. That does not make it a good card: check the rest as well. */
fun isCard(message: ByteArray) = message.decodeToString().startsWith(MARK)
```

Messages end in the same four ways as on a Mac.

**5. Call it, and stop when your app leaves the screen,** because Android then takes the microphone away. This
screen asks for the microphone, runs one swap at a time and says what is happening. Its button also stops the swap. The
display stays on meanwhile, because a phone that locks itself ends the swap. Put it beside `swapCards`, or move its functions into
an activity that you already have:

```kotlin
import android.Manifest.permission.RECORD_AUDIO
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager.PERMISSION_GRANTED
import android.os.Bundle
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import com.dweekly.cyrinx.messaging.SoundMessenger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch

/**
 * The one swap of the app. Turning the phone replaces the screen, which stops the swap. This object is
 * still there while that swap stops, and starts no other until it has.
 */
object CardSwap {
    /** What the screen shows. */
    data class State(val text: String, val running: Boolean = false, val stopping: Boolean = false)

    val state = MutableStateFlow(State("Hold the phones close together and tap on both."))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var messenger: SoundMessenger? = null

    /** Returns what [stop] needs, or null while the last swap has not ended. */
    @Synchronized
    fun start(context: Context, myCard: ByteArray): SoundMessenger? {
        if (messenger != null) return null
        val current = SoundMessenger(context)
        messenger = current
        state.value = State("Looking for the other phone. This can take a while.", running = true)
        scope.launch {
            val text = try {
                describe(swapCards(current, myCard, ::progress))
            } catch (e: SoundMessenger.StartException) {
                if (state.value.stopping) "Stopped." else "The sound can't start: ${e.message}"
            } catch (e: SoundMessenger.SendException) {
                "The card can't be sent: ${e.message}" // for example, it is too long
            }
            ended(text)
        }
        return current
    }

    /** Stops this swap, if it is still the one that runs. */
    @Synchronized
    fun stop(which: SoundMessenger?) {
        if (which == null || which !== messenger) return
        state.value = State("Stopping. This can take 40 seconds.", running = true, stopping = true)
        scope.launch { which.stop() }
    }

    /** Tells the person something while no swap runs. */
    @Synchronized
    fun say(text: String) {
        if (messenger == null) state.value = State(text)
    }

    @Synchronized
    private fun progress(text: String) {
        if (!state.value.stopping) state.value = State(text, running = true)
    }

    @Synchronized
    private fun ended(text: String) {
        messenger = null
        state.value = State(text)
    }

    /** A real app checks the card, shows it, and asks before it saves anything. Here its bytes are counted. */
    private fun describe(swap: Swap): String {
        val problem = swap.failure?.let { " Something went wrong: $it" } ?: ""
        if (!swap.found) return "No other phone was found.$problem"
        val theirs = swap.card?.let { "A card of ${it.size} bytes arrived." } ?: "No card arrived."
        val mine = when (swap.mine) {
            SoundMessenger.Outcome.Delivered -> "The other phone confirmed yours."
            SoundMessenger.Outcome.Unconfirmed -> "Yours may have arrived: nobody can tell."
            is SoundMessenger.Outcome.NotDelivered -> "Yours was not delivered."
            SoundMessenger.Outcome.Cancelled, null -> "Yours was not sent."
        }
        return "$theirs $mine$problem"
    }
}

class SwapActivity : Activity() {
    private val microphoneRequest = 1
    private val scope = CoroutineScope(Dispatchers.Default)
    private var watching: Job? = null // while this screen is in front
    private var swap: SoundMessenger? = null
    private var shown = CardSwap.state.value // what the button says and does goes by this
    private lateinit var button: Button
    private lateinit var status: TextView
    private lateinit var column: LinearLayout

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        button = Button(this)
        button.setOnClickListener { if (shown.running) CardSwap.stop(swap) else begin() }
        status = TextView(this)
        column = LinearLayout(this)
        column.orientation = LinearLayout.VERTICAL
        column.gravity = Gravity.CENTER
        column.addView(button)
        column.addView(status)
        setContentView(column)
    }

    private fun show(state: CardSwap.State) {
        shown = state
        status.text = state.text
        button.text = if (state.running) "Stop" else "Swap cards"
        button.isEnabled = !state.stopping
        column.keepScreenOn = state.running // a phone that locks itself would end the swap
    }

    private fun begin() {
        if (checkSelfPermission(RECORD_AUDIO) == PERMISSION_GRANTED) {
            CardSwap.start(this, "${MARK}Sam Example, sam@example.com".toByteArray())?.let { swap = it }
        } else {
            requestPermissions(arrayOf(RECORD_AUDIO), microphoneRequest) // the answer arrives below
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code != microphoneRequest || results.isEmpty()) return // empty when the question was interrupted
        if (results[0] != PERMISSION_GRANTED) {
            CardSwap.say("This needs the microphone. You can allow it in the phone's settings.")
        } else if (watching != null) {
            begin()
        }
    }

    override fun onStart() {
        super.onStart()
        watching = scope.launch { CardSwap.state.collect { runOnUiThread { show(it) } } }
    }

    override fun onStop() {
        super.onStop()
        watching?.cancel()
        watching = null
        CardSwap.stop(swap)
    }
}
```

Nothing else stops a messenger: one that you let go of keeps the microphone and the speaker.

## How long a message takes

**With the library itself.** On 2026-12-25 an app built from this guide ran on a Pixel 7a and a Moto G that lay in a
garage, at full volume. The distance and the noise were not recorded. Every message of the 14 runs arrived once,
unchanged, and was confirmed ([every run](research/message-library-garage-2026-12-25.md)):

| Measured with real sound, in seconds, lowest to highest | From the Pixel | From the Moto |
|---|---|---|
| Swapping cards, from the second tap until both were confirmed, 6 runs | 8.1 to 16.7 for the pair | |
| 40 bytes, from sending to confirmed, 3 runs each | 2.6 to 3.0 | 2.9 to 3.0 |
| 700 bytes, the same | 4.0 to 4.9 | 4.8 to 4.9 |
| 5,000 bytes, the same | 13.1 to 26.9 | 7.9 to 8.0 |
| 20,000 bytes, the same, 1 run each | 47.3 | 11.7 |

The two slowest messages of 5,000 bytes, 26.5 and 26.9 seconds, came when the Moto had connected first. A
likely cause [was fixed afterwards](https://github.com/dweekly/cyrinx/pull/387), but the library has not been timed
again. The chat app, with an older build, was slow in the same way when a first long
sound did not come; these runs kept no record of single sounds.

**Earlier, with the parts below the library.** More messages were timed the same day [in a test of the live
link](research/garage-quick-turns-2026-12-25.md), between the same two phones, lying still in the garage at full
volume:

| Measured, median (range), in seconds from sending to confirmed | The phone that opened the connection | The other phone |
|---|---|---|
| 40 bytes | 3.0 (2.9 to 3.0), 18 texts, earlier build | 2.6 (2.6 to 2.7), 18 texts, earlier build |
| 700 bytes | 4.9 (4.9 to 4.9), 4 messages, later build | 4.0 (4.0 to 5.5), 8 messages, later build |
| 5,000 bytes | 12.1 (12.1 to 12.7), 4 messages, earlier build | 11.3 (11.2 to 12.4), 4 messages, later build |

From starting the second phone until a text each way was confirmed took 10.5 seconds (8.8 to 12.7, 6 starts).

The later build lets the other phone send a longer message at once. In the earlier one, its 5,000 bytes took 14.5
seconds. The starts were timed with the earlier build, in separate runs.

These are messages sent while nothing else was being sent. Each 40-byte text went 3 seconds after the other phone's
text arrived. With another message under way, 300 or 700 bytes took 4.7 to 10.6 seconds in the earlier build.

All 176 messages of the trial were confirmed and none was sent twice, but a failure that happens once in
twenty tries could have been missed for the longer ones. Starts can also take much longer than these six did:
with an earlier build, [the slowest of 12](LIVE_LINK.md#what-has-and-has-not-been-shown) took 51 seconds,
because both phones had begun to greet at the same moment. The phones listened for phones only, where the
library listens for Macs too. Nobody has tried the short control sound in another room or with moving devices,
or exchanged messages with a Mac using it. An earlier version of the sound was played between a Mac and
phones, and the recordings were decoded afterwards.

The sample chat app, which also runs on the live link, was tried in several trials that day between the same two phones
in a garage, at full volume. The distance and the background noise were not recorded.
In each run one phone sent a text, a made-up contact card and a picture. All messages of every trial were confirmed
([every trial](../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)). Later builds confirmed pictures sooner:

| Measured, in seconds from sending to confirmed | An earlier trial, 14 runs | The latest trials |
|---|---|---|
| A text of about 70 bytes | 3.0 to 5.9 | 3.0 to 3.2 in 19 of 22 runs, 5.2 to 5.3 in 3 |
| A picture of 5,078 bytes | 12.6 to 14.8, 10 runs | 6.8 to 9.5, 14 runs; then [6.8 to 6.9, 8 runs](https://github.com/dweekly/cyrinx/pull/404), with the newest code |
| A picture of 8,461 bytes | 18.5 to 19.0, 2 runs | 6.8 to 11.9, 4 runs, code a little older |
| A picture of 21,318 bytes | 42.8 to 43.0, 2 runs | 17.5 to 17.7, 4 runs, code a little older |

In the latest trials both phones used the denser sound described below. The newest code also lets an app's quick answer
travel with the receipt, and starts a picture at once when the app sends it right after another message. The two larger
sizes have not been timed with that. This is one pair of phones in one place.

A picture counts as confirmed when the other app says that it has checked and opened it. The sizes of the text and
the card include the 34 bytes that the chat app adds to each message. A picture needs 95 more than its own size for
each part it is sent in; the largest one here went in two parts.
Whether the phones were moved was not recorded, so these
times say nothing about phones in the hand. Nobody has tried this in a noisy room or with a Mac.

With the short control sound, a Mac at one end has only been timed in simulation, with nothing in the way: no
echo and no noise, and a quarter of a second of delay in each direction. Expect real rooms to be slower. These
are 30 simulated runs for each figure, on 2026-12-25, with the formats that the library uses and the code of
that evening. They stop at the link's receipt, so they leave out the chat app's own check of a picture
([program and every run](../scratch/message_times/README.md)):

| Simulated median in seconds, 30 runs for each figure | Mac to phone | Phone to Mac |
|---|---|---|
| A contact card (90 bytes), from connected to confirmed | 3.0 | 3.0 |
| A long text (300 bytes), the same | 3.3 | 3.3 |
| 10,000 bytes, such as a small picture, the same | 5.9 | 6.4 |

Connecting took a median of 6.4 seconds in those 180 simulated runs, and the longest took 12.7.

In a simulation of an earlier version that day, 90 bytes took the same time, 300 bytes took 4.8 seconds, and 10,000 took
7.4 from a Mac and 7.9 from a phone. Since then a message that fits in one data sound can carry its announcement in the
unused end of that sound, if the other device can read that ([pull request
382](https://github.com/dweekly/cyrinx/pull/382)). With enough room, and nothing more to send, the sound hands over the
turn as well. Otherwise separate sounds are needed, as before. The app library's measured times above are from
before this change.

Before the dense sound, the same simulated 10,000 bytes from a phone took 20.8 seconds. A phone can now send a long message in
a denser sound, if the other device can read that and its last few sounds were strong and steady. [In 20
simulated rooms](LIVE_LINK.md#bearer-mapping-and-airtime) with still phones, 10,800 bytes were confirmed
sooner in 27 of 40 tries and later in 6. With phones held in the hand there was no clear gain. The real
messages of 5,000 and 20,000 bytes above were sent by a build that has it; which sounds the phones chose was
not recorded.

**When a phone is held or moves slowly**, its echoes change during a sound, and parts of a long message can get
lost. Since 2026-12-25 the receiver can try again by following those changes ([pull request
380](https://github.com/dweekly/cyrinx/pull/380)). In each of 24 simulated rooms, a message of 10,800 bytes was sent
twice between two phones, once with both held in the hand and once with one carried at 3 cm/s, far slower than
walking. All 48 were confirmed within two minutes; without the change 38 were. The usual time was 22 seconds and the
slowest 41. That is simulated only: no moving phone has been tried with real sound. A Mac's own long sound does not
use this.

**Keep short messages short.** A message of up to 238 bytes, counting anything your app adds, travels in one sound
of 0.8 or 1.2 seconds. A longer one has to be announced, in a sound of its own or in the
unused end of its only data sound. A few sentences, up to 744 bytes, take one data
sound of 1.4 seconds, and up to 1,488 bytes can take two. More than that takes sounds of about 4 seconds, each with up
to 10,416 bytes from a Mac, and from a phone 2,728, or 11,656 [while it hears the other device
clearly](LIVE_LINK.md). The last part can go in short ones.
A Mac can also send the phones' long sound, which carries less but breaks less easily. It does so for messages of up
to 2,728 bytes that do not go in short sounds, and it may for the rest of a longer one after much of it was lost. In
simulation that helped with a device held in the hand; it has [not been tried on real
devices](SESSION_MESSAGES.md#the-sturdy-data-frame).

**Why is this slower than the headline speed?** The 65.9 kbps benchmark is a phone resting on the laptop, sending
one way without a pause for replies. The simulated picture above moves at about 13 kbps. The devices take turns, and
the desk formats carry less than the benchmark one, partly because they have long guard times for echoes: by
calculation, at most about 21 kbps from a Mac, and from a phone about 5 in its usual long sound or 21 in the dense one.

To try a file of your own, of up to 32,768 bytes, silently on a Mac:

```sh
swift run -c release cyrinx-air-link --dry-run --send-file photo.jpg
```

This is a different simulation, with a little echo and noise, so its times will not match the table.
The time it prints counts from the start, so it includes connecting, and 6 seconds of waiting at the end.

**Update both devices.** Until 2026-12-24 every "your turn" and "got it" was a sound of about 4 seconds. In [a
trial at about half volume that day](research/garage-short-sounds-2026-12-24.md) the two phones needed 57.8 seconds
(53.2 to 64.3) with it to connect and swap texts, and 12.4 with the short one. An app on the
old default and one on the new do not hear each other's control sounds, so they cannot connect. [The live link
page](LIVE_LINK.md#bearer-mapping-and-airtime) explains the two sounds and how to choose the old one, which
`SoundMessenger` does not offer.

A `SoundMessenger` message can have up to 32,768 bytes. For more, raise `maxMessageBytes` on both devices, to
at most 65,536.

The sample chat apps can send small pictures; the iPhone one has run only in Apple's simulator, never on an
iPhone. They shrink each picture to one of three sizes and check what arrives before showing it. From a phone
the sizes are at most 5,361, 10,817 or 32,451 bytes, and the largest goes in up to three parts. A Mac's data
sounds hold more, so from there they are at most 10,321, 20,737 or 31,153 bytes, each in one part. A picture
that fills the smallest size needs one long data sound from a Mac. From a phone it needs two of the usual
ones, or one dense one. The [picture format](../Apps/Chat/ENVELOPE.md#12-picture-part-body-kind-0x03) and
[more times](../Apps/Chat/LIVE.md#pictures) are written down if you want to do the same.

## iPhone, and turning bytes into sound yourself

The codec is in version 2.0 for iOS 17 and newer: it turns bytes into sound samples and a recording back into
bytes. An earlier Swift version of the decoder was [measured on an iPhone](IOS_HIL.md); the released one has
not been. If you use the codec alone, your app must play and record the sound, find the other device and send
again what was lost. Start with [Using the library](../README.md#using-the-library-swiftpm). For devices apart
on a desk use [`BatchPHY`](BATCH_PHY.md#desk-profiles), which is new in the test version: ask for
`exact: "3.0.0-beta.1"`.

`SoundMessenger` compiles for an iPhone, but `start` throws `notSupportedHere`. Code that plays, records and
connects on an iPhone is there, below the library, and has never run on one. In Apple's simulator, two
copies of the chat app connected and confirmed texts through [a silent virtual sound
device](../Apps/Chat/LIVE.md), with no air in between. So treat it as something to try, not to ship. Even `LiveLinkAudioIO.plan` takes over your app's audio settings and can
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

// Two devices swap contact cards by sound, with SoundMessenger.
// docs/ADD_TO_YOUR_APP.md walks through it, and docs/MESSAGING.md describes the library.
//
//   swift run -c release cyrinx-example-add-to-your-app
//       Both devices are in this program and hear each other through memory. Silent.
//   swift run -c release cyrinx-example-add-to-your-app --play-sound
//       This Mac is one device. PLAYS SOUND and records from the microphone; macOS asks to let the
//       terminal use it. The other device must send a message too: docs/ADD_TO_YOUR_APP.md gives the
//       command for an Android phone.

import CyrinxMessaging
import Foundation

func card(first: String, last: String, email: String) -> Data {
    let lines = [
        "BEGIN:VCARD", "VERSION:3.0", "N:\(last);\(first);;;", "FN:\(first) \(last)", "EMAIL:\(email)",
        "END:VCARD", "",
    ]
    return Data(lines.joined(separator: "\r\n").utf8)
}

/// Swaps cards with the first device that connects, then stops. Returns what that device sent, or nil if
/// either half failed.
func swapCards(_ messenger: SoundMessenger, name: String, myCard: Data) async throws -> Data? {
    var partner: SoundMessenger.Connection?  // the one connection that this swap belongs to
    var received: Data?
    var delivered = false

    try await messenger.start()
    for await event in messenger.events {
        switch event {
        case .connected(let connection) where partner == nil:
            print("\(name): connected")
            partner = connection
            do {
                try await messenger.send(myCard, on: connection)
            } catch SoundMessenger.SendError.notConnected {
                // The connection has ended already. Read on: what the device sent can still arrive.
            }
        case .received(let message, let connection) where connection == partner && received == nil:
            // A stranger sent this. A real app checks that it is a card, limits its size and asks the
            // person before saving it. Here it is only counted.
            print("\(name): received \(message.count) bytes")
            received = message
        case .sent(_, let outcome):
            print("\(name): my card: \(outcome)")
            delivered = outcome == .delivered
            // It ended another way: stop and say so. A real app offers to try again.
            if !delivered { await messenger.stop() }
        case .disconnected(let connection) where connection == partner:
            // The next connection may be to somebody else, so the swap ends here. What had already arrived
            // still comes out of `events`.
            await messenger.stop()
        case .failed(let failure):
            print("\(name): stopped by itself: \(failure)")
        default:
            break
        }
        // Stopping first tries to send the confirmation that the other device may still wait for.
        if delivered && received != nil { await messenger.stop() }
    }
    return delivered ? received : nil
}

/// Stops the messengers after a while, in case the other device never answers.
func stop(_ messengers: [SoundMessenger], afterSeconds seconds: UInt64) -> Task<Void, Error> {
    Task {
        try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        print("Time is up. Stopping.")
        for messenger in messengers { await messenger.stop() }
    }
}

/// Two devices in one program. No speaker, room or noise, so success says nothing about real rooms.
func runInMemory() async throws -> Bool {
    let (mac, phone) = SoundMessenger.pair()
    let limit = stop([mac, phone], afterSeconds: 60)
    defer { limit.cancel() }
    let ada = card(first: "Ada", last: "Example", email: "ada@example.com")
    let bo = card(first: "Bo", last: "Example", email: "bo@example.com")
    async let atMac = swapCards(mac, name: "Mac", myCard: ada)
    async let atPhone = swapCards(phone, name: "Phone", myCard: bo)
    let (macGot, phoneGot) = try await (atMac, atPhone)
    return macGot == bo && phoneGot == ada
}

/// This Mac's real speaker and microphone. It begins to stop after four minutes, which can take 40
/// seconds more.
func runWithSound() async throws -> Bool {
    let messenger = SoundMessenger()
    let limit = stop([messenger], afterSeconds: 240)
    defer { limit.cancel() }
    print("Playing sound and listening. The other device has to be close, and running Cyrinx.")
    let mine = card(first: "Ada", last: "Example", email: "ada@example.com")
    return try await swapCards(messenger, name: "This Mac", myCard: mine) != nil
}

do {
    let good: String
    let swapped: Bool
    switch CommandLine.arguments.dropFirst() {
    case []:
        good = "Both cards arrived."
        swapped = try await runInMemory()
    case ["--play-sound"]:
        // All that one end can know: not whether the other device heard the last confirmation.
        good = "My card was confirmed, and the same device sent me a message."
        swapped = try await runWithSound()
    default:
        print("Usage: cyrinx-example-add-to-your-app [--play-sound]")
        exit(2)
    }
    print(swapped ? good : "The swap was not completed.")
    exit(swapped ? 0 : 1)
} catch {
    print("Stopped: \(error.localizedDescription)")
    exit(1)
}

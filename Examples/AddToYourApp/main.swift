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

/// Sends one card, waits for one message, and stops. Returns what arrived, or nil if either half failed.
func swapCards(_ messenger: SoundMessenger, name: String, myCard: Data) async throws -> Data? {
    var received: Data?
    var sent: SoundMessenger.SendID?
    var delivered = false

    try await messenger.start()
    for await event in messenger.events {
        switch event {
        case .connected(let connection):
            print("\(name): connected")
            // The next connection may be to somebody else, and sending again could deliver a card twice.
            // A real app asks the person. This one sends once.
            if sent == nil {
                // The number comes first, because the outcome can arrive before `send` returns.
                let id = SoundMessenger.SendID()
                sent = id
                try await messenger.send(myCard, on: connection, id: id)
            }
        case .received(let message, _):
            // A stranger sent this. A real app checks that it is a card, limits its size and asks the
            // person before saving it. Here it is only counted.
            print("\(name): received \(message.count) bytes")
            received = message
        case .sent(let id, let outcome) where id == sent:
            print("\(name): my card: \(outcome)")
            delivered = outcome == .delivered
            // It ended another way: stop and say so. A real app offers to try again.
            if !delivered { await messenger.stop() }
        case .failed(let failure):
            print("\(name): stopped by itself: \(failure)")
        case .peerFound, .peerLost, .disconnected, .sent, .stopped:
            break
        }
        // Saying goodbye also delivers the confirmation that the other device may still wait for.
        if delivered && received != nil { await messenger.stop() }
    }
    return delivered ? received : nil
}

/// Two devices in one program. No speaker, room or noise, so success says nothing about real rooms.
func runInMemory() async throws -> Bool {
    let (mac, phone) = SoundMessenger.pair()
    let ada = card(first: "Ada", last: "Example", email: "ada@example.com")
    let bo = card(first: "Bo", last: "Example", email: "bo@example.com")
    async let atMac = swapCards(mac, name: "Mac", myCard: ada)
    async let atPhone = swapCards(phone, name: "Phone", myCard: bo)
    let (macGot, phoneGot) = try await (atMac, atPhone)
    return macGot == bo && phoneGot == ada
}

/// This Mac's real speaker and microphone, for at most four minutes.
func runWithSound() async throws -> Bool {
    let messenger = SoundMessenger()
    let limit = Task {
        try await Task.sleep(nanoseconds: 240_000_000_000)
        print("Four minutes are over. Saying goodbye.")
        await messenger.stop()
    }
    defer { limit.cancel() }
    print("Playing sound and listening. The other device has to be close, and running Cyrinx.")
    let mine = card(first: "Ada", last: "Example", email: "ada@example.com")
    return try await swapCards(messenger, name: "This Mac", myCard: mine) != nil
}

do {
    let arguments = CommandLine.arguments.dropFirst()
    let swapped: Bool
    switch arguments.first {
    case nil: swapped = try await runInMemory()
    case "--play-sound" where arguments.count == 1: swapped = try await runWithSound()
    default:
        print("Usage: cyrinx-example-add-to-your-app [--play-sound]")
        exit(2)
    }
    print(swapped ? "Both cards arrived." : "The cards were not both confirmed.")
    exit(swapped ? 0 : 1)
} catch {
    print("Stopped: \(error.localizedDescription)")
    exit(1)
}

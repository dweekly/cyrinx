// Two devices swap contact cards by sound, with the least code an app needs.
// docs/ADD_TO_YOUR_APP.md walks through it.
//
//   swift run -c release cyrinx-example-add-to-your-app
//       Both devices are in this program and the sound is passed between them in memory. Silent.
//   swift run -c release cyrinx-example-add-to-your-app --play-sound
//       This Mac is one device. PLAYS SOUND and records from the microphone. The other device must
//       be an Android phone running the test app's `link` command.

import CCyrinx
import Foundation

#if os(macOS)
    import Cyrinx
#endif

func card(name: String, email: String) -> [UInt8] {
    Array("BEGIN:VCARD\r\nVERSION:3.0\r\nFN:\(name)\r\nEMAIL:\(email)\r\nEND:VCARD\r\n".utf8)
}

/// What an app does with each event. Returns true once this device's card is confirmed and the other
/// device's card is here.
struct Exchange {
    let name: String
    let myCard: [UInt8]
    var delivered = false
    var received = false

    mutating func handle(_ events: [SoundLink.Event], on link: SoundLink) throws -> Bool {
        for event in events {
            switch event {
            case .connected:
                print("\(name): connected")
                if !delivered { try link.send(myCard) }
            case .disconnected:
                print("\(name): disconnected")
            case .received(let bytes):
                // A stranger sent this. A real app checks it is a card, limits its size and asks the
                // person before saving it. Here it is only counted.
                print("\(name): received \(bytes.count) bytes")
                received = true
            case .delivered:
                print("\(name): my card arrived")
                delivered = true
            case .notDelivered(_, let mayHaveArrived):
                print("\(name): my card was not confirmed" + (mayHaveArrived ? ", but may have arrived" : ""))
            case .stopped:
                print("\(name): stopped")
            }
        }
        return delivered && received
    }
}

/// Two devices in one program. Each hears the other's samples directly: no speaker, room or noise, so
/// success here says that the code is right, not that sound will carry in a room.
func runInMemory() throws -> Bool {
    let a = try SoundLink(sendProfile: 12, receiveProfile: 14, microphones: 1)
    let b = try SoundLink(sendProfile: 14, receiveProfile: 12, microphones: 1)
    var atA = Exchange(name: "A", myCard: card(name: "Ada Example", email: "ada@example.com"))
    var atB = Exchange(name: "B", myCard: card(name: "Bo Example", email: "bo@example.com"))
    try a.start()
    try b.start()

    let step = 480  // 10 ms at 48,000 samples a second
    var fromA = [Float](repeating: 0, count: step)
    var fromB = [Float](repeating: 0, count: step)
    for tick in 0..<(180 * 100) {  // at most 180 seconds of sound
        _ = cyrinx_link_render(a.handle, &fromA, step)
        _ = cyrinx_link_render(b.handle, &fromB, step)
        _ = cyrinx_link_push_capture(a.handle, fromB, step)
        _ = cyrinx_link_push_capture(b.handle, fromA, step)
        let doneA = try atA.handle(a.update(), on: a)
        let doneB = try atB.handle(b.update(), on: b)
        if doneA && doneB {
            print("Both cards arrived after \(tick / 100) seconds of sound.")
            return true
        }
    }
    return false
}

#if os(macOS)
    /// This Mac's end, with real sound.
    func playWithSound() throws -> Bool {
        let route = try LiveLinkAudioIO.plan(speakers: .both, capture: .automatic)
        let link = try SoundLink(
            sendProfile: 12, receiveProfile: 14, microphones: route.captureChannels.count)
        let audio = try LiveLinkAudioIO(link: link.handle, route: route)
        try audio.start()
        defer { audio.stop() }
        try link.start()

        var exchange = Exchange(name: "Mac", myCard: card(name: "Ada Example", email: "ada@example.com"))
        var done = false
        // Once done, carry on for 6 seconds, so that the other device can hear our last receipt.
        var deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            if try exchange.handle(link.update(), on: link), !done {
                done = true
                deadline = Date().addingTimeInterval(6)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // The sound keeps running until `defer` ends it, so that the link can finish stopping.
        try link.stop()
        let stopBy = Date().addingTimeInterval(10)
        stopping: while Date() < stopBy {
            for case .stopped in try link.update() { break stopping }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return done
    }
#endif

if CommandLine.arguments.contains("--play-sound") {
    #if os(macOS)
        exit(try playWithSound() ? 0 : 1)
    #else
        print("--play-sound needs a Mac")
        exit(2)
    #endif
}
exit(try runInMemory() ? 0 : 1)

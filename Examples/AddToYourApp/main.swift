// Two devices swap contact cards by sound, with the least code an app needs.
// docs/ADD_TO_YOUR_APP.md walks through it.
//
//   swift run -c release cyrinx-example-add-to-your-app
//       Both devices are in this program and the sound is passed between them in memory. Silent.
//   swift run -c release cyrinx-example-add-to-your-app --play-sound
//       This Mac is one device. PLAYS SOUND and records from the microphone; macOS asks to let the
//       terminal use it. The other device must send a message too: docs/ADD_TO_YOUR_APP.md gives the
//       command for an Android phone.

import CCyrinx
import Foundation

#if os(macOS)
    import Cyrinx
#endif

func card(first: String, last: String, email: String) -> [UInt8] {
    let lines = [
        "BEGIN:VCARD", "VERSION:3.0", "N:\(last);\(first);;;", "FN:\(first) \(last)", "EMAIL:\(email)",
        "END:VCARD", "",
    ]
    return Array(lines.joined(separator: "\r\n").utf8)
}

/// What an app does with each event, for one exchange over one connection.
struct Exchange {
    let name: String
    let myCard: [UInt8]
    private(set) var received: [UInt8]?
    private(set) var problem: String?
    private(set) var disconnected = false
    private var sent: UInt64?
    private var delivered = false

    init(name: String, myCard: [UInt8]) {
        self.name = name
        self.myCard = myCard
    }

    /// My card is confirmed and the other device's message is here.
    var isDone: Bool { delivered && received != nil }

    mutating func handle(_ events: [SoundLink.Event], on link: SoundLink) throws {
        for event in events {
            switch event {
            case .connected:
                print("\(name): connected")
                // After a lost connection the next one may be to somebody else, and sending again could
                // deliver a card twice. A real app asks the person. This one sends once.
                if sent == nil { sent = try link.send(myCard) }
            case .disconnected:
                print("\(name): disconnected")
                disconnected = true
                // Before anything was sent, this was only a failed attempt, and the link tries again.
                if sent != nil && !isDone { problem = "the connection ended too early" }
            case .received(let bytes):
                // A stranger sent this. A real app checks that it is a card, limits its size and asks
                // the person before saving it. Here it is only counted.
                print("\(name): received \(bytes.count) bytes")
                received = bytes
            case .delivered(let number) where number == sent:
                print("\(name): my card arrived")
                delivered = true
            case .notDelivered(let number, let mayHaveArrived) where number == sent:
                problem = "my card was not confirmed" + (mayHaveArrived ? ", but it may have arrived" : "")
            case .delivered, .notDelivered:
                break
            case .eventsLost:
                problem = "some events were lost"
            case .failed:
                problem = "the link failed"
            }
        }
    }
}

/// Two devices in one program. Each hears the other's samples directly: no speaker, room or noise, so
/// success is one simulated exchange and says nothing about how sound carries in a room.
func runInMemory() throws -> Bool {
    let a = try SoundLink(sendProfile: 12, receiveProfile: 14, microphones: 1)
    let b = try SoundLink(sendProfile: 14, receiveProfile: 12, microphones: 1)
    var atA = Exchange(name: "A", myCard: card(first: "Ada", last: "Example", email: "ada@example.com"))
    var atB = Exchange(name: "B", myCard: card(first: "Bo", last: "Example", email: "bo@example.com"))
    try a.start()
    try b.start()

    let step = 480  // 10 ms at 48,000 samples a second
    var fromA = [Float](repeating: 0, count: step)
    var fromB = [Float](repeating: 0, count: step)
    var saidGoodbye = false
    for tick in 0..<(240 * 100) {  // at most 240 seconds of sound
        try check(cyrinx_link_render(a.handle, &fromA, step))
        try check(cyrinx_link_render(b.handle, &fromB, step))
        try check(cyrinx_link_push_capture(a.handle, fromB, step))
        try check(cyrinx_link_push_capture(b.handle, fromA, step))
        try atA.handle(a.update(), on: a)
        try atB.handle(b.update(), on: b)
        // Whoever is finished first hangs up. That still sends the receipt the other is waiting for.
        if !saidGoodbye, atA.isDone || atB.isDone {
            try (atA.isDone ? a : b).disconnect()
            saidGoodbye = true
        }
        if atA.isDone && atB.isDone {
            guard atA.received == atB.myCard, atB.received == atA.myCard else {
                print("A card arrived with the wrong contents.")
                return false
            }
            print("Both cards arrived after \(tick / 100) seconds of sound.")
            return true
        }
        if let problem = atA.problem ?? atB.problem {
            print("Stopped: \(problem).")
            return false
        }
    }
    print("Gave up after 240 seconds of sound.")
    return false
}

func check(_ status: Int32) throws {
    if status != CYRINX_STATUS_OK { throw SoundLink.Failure(call: "passing sound", status: status) }
}

#if os(macOS)
    /// This Mac's end, with real sound.
    func playWithSound() throws -> Bool {
        let route = try LiveLinkAudioIO.plan(speakers: .both, capture: .automatic)
        let link = try SoundLink(
            sendProfile: 12, receiveProfile: 14, microphones: route.captureChannels.count)
        // `audio` uses the link without keeping it alive, so make sure that it outlives the sound.
        return try withExtendedLifetime(link) {
            let audio = try LiveLinkAudioIO(link: link.handle, route: route)
            try audio.start()
            defer { audio.stop() }
            return try exchangeCards(on: link)
        }
    }

    func exchangeCards(on link: SoundLink) throws -> Bool {
        var exchange = Exchange(
            name: "Mac", myCard: card(first: "Ada", last: "Example", email: "ada@example.com"))

        /// Runs the link until `finished` or the time is up. Returns whether it finished.
        func run(seconds: Double, until finished: () -> Bool) throws -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !finished() {
                if Date() > deadline { return false }
                try exchange.handle(link.update(), on: link)
                Thread.sleep(forTimeInterval: 0.01)
            }
            return true
        }

        try link.start()
        if try !run(seconds: 180, until: { exchange.isDone || exchange.problem != nil }) {
            print("Gave up after 3 minutes.")
        }
        // Hang up first: that sends the receipt the other device is waiting for.
        if exchange.isDone && !exchange.disconnected {
            try link.disconnect()
            if try !run(seconds: 60, until: { exchange.disconnected }) {
                print("The other device may not have heard that its message arrived.")
            }
        }
        // The sound must keep running until the link has stopped.
        try link.stop()
        if try !run(seconds: 10, until: { link.isStopped }) { print("The link did not stop in time.") }
        if let problem = exchange.problem { print("Stopped: \(problem).") }
        return exchange.isDone
    }
#endif

do {
    if CommandLine.arguments.contains("--play-sound") {
        #if os(macOS)
            exit(try playWithSound() ? 0 : 1)
        #else
            print("--play-sound needs a Mac.")
            exit(2)
        #endif
    }
    exit(try runInMemory() ? 0 : 1)
} catch {
    print("Failed: \(error)")
    exit(1)
}

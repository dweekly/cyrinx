import Foundation
import Testing

@testable import CyrinxMessaging

/// Sound that a test moves, or that does not open. Unlike the joined pair, the messenger serves itself, as it does
/// with a real microphone.
private final class HandMovedSound: MessengerSound, @unchecked Sendable {
    let needsPump = true
    var refusal: SoundMessenger.StartError?
    private(set) var link: MessengerLink?
    private(set) var detached = 0

    func askPermission() async throws {}
    func prepare() throws -> Int { 1 }
    func attach(_ link: MessengerLink) throws {
        if let refusal { throw refusal }
        self.link = link
    }
    func detach() { detached += 1 }
    func problem() -> String? { nil }

    /// 10 ms of silence, heard and played.
    func move() {
        var samples = [Float](repeating: 0, count: 480)
        link?.render(&samples)
        link?.hear([Float](repeating: 0, count: 480))
    }
}

@Suite("SoundMessenger: sound that stops and messages given up")
struct SoundMessengerTroubleTests {
    @Test("Sound that stands still for five seconds, and no less, is a failure", .timeLimit(.minutes(10)))
    func standingStill() async throws {
        let sound = HandMovedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        try await messenger.start()
        // On a busy machine this loop can stand still too, so its longest pause counts.
        var (moved, longest) = (ContinuousClock.now, Duration.zero)
        for _ in 0..<100 {
            sound.move()
            longest = max(longest, moved.duration(to: .now))
            moved = .now
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        var events: [SoundMessenger.Event] = []
        for await event in messenger.events { events.append(event) }
        #expect(max(longest, moved.duration(to: .now)) > .seconds(5))
        #expect(events == [.failed(.soundStopped("the microphone and speaker went silent")), .stopped])
        #expect(sound.detached == 1)
    }

    @Test("Sound that does not open leaves the messenger ready for another try")
    func refusedSound() async throws {
        let sound = HandMovedSound()
        let refusal = SoundMessenger.StartError.soundUnavailable("in use")
        sound.refusal = refusal
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        await #expect(throws: refusal) { try await messenger.start() }
        #expect(sound.detached == 0)  // it was never attached
        sound.refusal = nil
        try await messenger.start()
        await messenger.stop(goodbyeWithin: 0)
        #expect(sound.detached == 1)
    }

    @Test(
        "A message given up while another plays is never heard, and the next one is",
        .timeLimit(.minutes(10)))
    func cancelWaiting() async throws {
        let (a, b) = SoundMessenger.pair()
        try await a.start()
        try await b.start()
        var (fromA, fromB) = (a.events.makeAsyncIterator(), b.events.makeAsyncIterator())
        var toB: SoundMessenger.Connection?
        while toB == nil, let event = await fromA.next() {
            if case .connected(let connection) = event { toB = connection }
        }
        let connection = try #require(toB)
        let (long, short) = (Data(repeating: 7, count: 3_000), Data("and this".utf8))
        let first = try await a.send(long, on: connection)
        let second = try await a.send(Data("never mind".utf8), on: connection)
        await a.cancel(second)
        let third = try await a.send(short, on: connection)
        var outcomes: [SoundMessenger.SendID: SoundMessenger.Outcome] = [:]
        while outcomes.count < 3, let event = await fromA.next() {
            if case .sent(let id, let outcome) = event { outcomes[id] = outcome }
        }
        #expect(outcomes == [first: .delivered, second: .cancelled, third: .delivered])
        await b.stop(goodbyeWithin: 0)
        await a.stop(goodbyeWithin: 0)
        var received: [Data] = []
        while let event = await fromB.next() {
            if case .received(let message, _) = event { received.append(message) }
        }
        #expect(received == [long, short])
    }
}

import CCyrinx
import Foundation
import Testing

@testable import CyrinxMessaging

/// Everything one messenger reported, gathered by a task of its own.
private final class Reader: Sendable {
    let task: Task<[SoundMessenger.Event], Never>
    private let connections: AsyncStream<SoundMessenger.Connection>
    private let messages: AsyncStream<Data>
    private let outcomes: AsyncStream<SoundMessenger.Outcome>

    init(_ messenger: SoundMessenger) {
        let (connections, connected) = AsyncStream.makeStream(of: SoundMessenger.Connection.self)
        let (messages, received) = AsyncStream.makeStream(of: Data.self)
        let (outcomes, sent) = AsyncStream.makeStream(of: SoundMessenger.Outcome.self)
        self.connections = connections
        self.messages = messages
        self.outcomes = outcomes
        let events = messenger.events
        task = Task {
            var all: [SoundMessenger.Event] = []
            for await event in events {
                all.append(event)
                switch event {
                case .connected(let connection): connected.yield(connection)
                case .received(let message, _): received.yield(message)
                case .sent(_, let outcome): sent.yield(outcome)
                default: break
                }
            }
            connected.finish()
            received.finish()
            sent.finish()
            return all
        }
    }

    func connection() async throws -> SoundMessenger.Connection {
        try #require(await connections.first { _ in true })
    }

    func message() async throws -> Data { try #require(await messages.first { _ in true }) }
    func outcome() async throws -> SoundMessenger.Outcome { try #require(await outcomes.first { _ in true }) }
}

/// A link without any sound: its clock stands still unless a test moves it.
private final class ScriptedSound: MessengerSound, @unchecked Sendable {
    let needsPump = false
    var trouble: String?
    var refusal: SoundMessenger.StartError?
    var whileAsking: (@Sendable () async -> Void)?
    var whileOpening: (@Sendable () -> Void)?
    private(set) var attached = 0
    private(set) var detached = 0

    func askPermission() async throws {
        await whileAsking?()
        if let refusal { throw refusal }
    }
    func prepare() throws -> Int { 1 }
    func attach(_ link: MessengerLink) throws {
        attached += 1
        whileOpening?()
    }
    func detach() { detached += 1 }
    func problem() -> String? { trouble }
}

/// The time limits are meant to catch a hang, not a slow machine. Under a sanitizer, with the whole package's tests
/// running at once, one of these took 213 s on a hosted Mac.
@Suite("SoundMessenger: two joined messengers, simulated")
struct SoundMessengerPairTests {
    @Test(
        "Messages arrive both ways, each with one outcome, and stopping ends the events",
        .timeLimit(.minutes(10)))
    func exchange() async throws {
        let (a, b) = SoundMessenger.pair()
        let (atA, atB) = (Reader(a), Reader(b))
        try await a.start()
        try await b.start()
        let (toB, toA) = (try await atA.connection(), try await atB.connection())
        #expect(toB.peer != toA.peer)
        let (hello, answer) = (Data("hello".utf8), Data((0..<3_000).map { UInt8($0 % 251) }))
        let first = SoundMessenger.SendID()
        #expect(try await a.send(hello, on: toB, id: first) == first)
        #expect(try await atB.message() == hello)
        try await b.send(answer, on: toA)
        #expect(try await atA.message() == answer)
        #expect(try await atA.outcome() == .delivered)
        #expect(try await atB.outcome() == .delivered)

        async let stopA: Void = a.stop()
        async let stopB: Void = b.stop()
        _ = await (stopA, stopB)
        let (eventsA, eventsB) = (await atA.task.value, await atB.task.value)
        #expect(eventsA.last == .stopped && eventsB.last == .stopped)
        #expect(eventsA.filter { $0 == .sent(first, .delivered) }.count == 1)
        #expect(
            eventsA.contains(.received(answer, from: toB)) && eventsB.contains(.received(hello, from: toA)))
        #expect(eventsA.contains(.peerFound(toB.peer)) && eventsA.contains(.disconnected(toB)))
        await #expect(throws: SoundMessenger.SendError.notConnected) { try await a.send(hello, on: toB) }
        await #expect(throws: SoundMessenger.StartError.alreadyStarted) { try await a.start() }
    }

    @Test(
        "Two devices of the same kind hear each other", .timeLimit(.minutes(10)),
        arguments: [SoundMessenger.Configuration.Device.computer, .phone])
    func sameKind(device: SoundMessenger.Configuration.Device) async throws {
        let air = JoinedAir()
        let a = SoundMessenger(configuration: .init(device: device), sound: air.end(0))
        let b = SoundMessenger(configuration: .init(device: device), sound: air.end(1))
        air.connect(a, b)
        let (atA, atB) = (Reader(a), Reader(b))
        try await a.start()
        try await b.start()
        try await a.send(Data("hello".utf8), on: try await atA.connection())
        #expect(try await atB.message() == Data("hello".utf8))
        #expect(try await atA.outcome() == .delivered)
        await a.stop(goodbyeWithin: 0)
        await b.stop(goodbyeWithin: 0)
    }

    @Test("A device that stops right after a message arrived still confirms it", .timeLimit(.minutes(10)))
    func owedReceipt() async throws {
        let (a, b) = SoundMessenger.pair()
        let (atA, atB) = (Reader(a), Reader(b))
        try await a.start()
        try await b.start()
        let toB = try await atA.connection()
        try await a.send(Data("one last thing".utf8), on: toB)
        _ = try await atB.message()
        await b.stop()
        #expect(await atB.task.value.last == .stopped)
        #expect(try await atA.outcome() == .delivered)
        await a.stop(goodbyeWithin: 0)
        #expect(await atA.task.value.last == .stopped)
    }

    @Test("Bad messages are refused at once, and a given-up one ends", .timeLimit(.minutes(10)))
    func refusals() async throws {
        let (a, b) = SoundMessenger.pair(maxMessageBytes: 100)
        let atA = Reader(a)
        let atB = Reader(b)
        try await a.start()
        try await b.start()
        let toB = try await atA.connection()
        await #expect(throws: SoundMessenger.SendError.empty) { try await a.send(Data(), on: toB) }
        await #expect(throws: SoundMessenger.SendError.tooLong(limit: 100)) {
            try await a.send(Data(count: 101), on: toB)
        }
        // The same numbers, from another messenger.
        let stranger = SoundMessenger.Connection(id: toB.id, peer: toB.peer, owner: UUID())
        await #expect(throws: SoundMessenger.SendError.notConnected) {
            try await a.send(Data([1]), on: stranger)
        }
        let id = try await a.send(Data([1]), on: toB)
        await #expect(throws: SoundMessenger.SendError.duplicateID) {
            try await a.send(Data([2]), on: toB, id: id)
        }
        await a.cancel(id)
        let outcome = try await atA.outcome()
        #expect([.cancelled, .unconfirmed, .delivered].contains(outcome), "\(outcome)")
        async let stopA: Void = a.stop()
        async let stopB: Void = b.stop()
        _ = await (stopA, stopB)
        _ = await atB.task.value
    }

    @Test("Letting go of a messenger ends its events", .timeLimit(.minutes(10)))
    func lettingGo() async throws {
        weak var link: JoinedAir?
        let id = SoundMessenger.SendID()
        let (atA, atB) = try await { () async throws -> (Reader, Reader) in
            let air = JoinedAir()
            link = air
            let a = SoundMessenger(configuration: .init(device: .computer), sound: air.end(0))
            let b = SoundMessenger(configuration: .init(device: .phone), sound: air.end(1))
            air.connect(a, b)
            let readers = (Reader(a), Reader(b))
            try await a.start()
            try await b.start()
            try await a.send(Data("never mind".utf8), on: try await readers.0.connection(), id: id)
            return readers
        }()
        let (eventsA, eventsB) = (await atA.task.value, await atB.task.value)
        #expect(eventsA.filter { if case .sent(id, _) = $0 { true } else { false } }.count == 1)
        #expect(eventsA.last == .stopped && eventsB.last == .stopped)
        while link != nil { try await Task.sleep(nanoseconds: 1_000_000) }  // the simulated sound ends too
    }

    @Test("Messages that arrived but were not read outlive stop", .timeLimit(.minutes(10)))
    func unreadBacklog() async throws {
        let air = JoinedAir()
        let a = SoundMessenger(configuration: .init(device: .computer), sound: air.end(0))
        let b = SoundMessenger(configuration: .init(device: .phone), sound: air.end(1), maxUnread: 0)
        air.connect(a, b)
        let atA = Reader(a)
        try await a.start()
        try await b.start()
        let toB = try await atA.connection()
        // Its link holds 7 of them, and the last waits in the session engine.
        for number in 0..<7 { try await a.send(Data([UInt8(number)]), on: toB) }
        #expect(try await atA.outcome() == .delivered)
        try await a.send(Data([7]), on: toB)
        for _ in 1..<8 { #expect(try await atA.outcome() == .delivered) }
        await b.stop(goodbyeWithin: 0)
        await a.stop(goodbyeWithin: 0)
        let received = await Reader(b).task.value.compactMap { event -> UInt8? in
            if case .received(let message, _) = event { message.first } else { nil }
        }
        #expect(received == Array(0..<8))
    }
}

@Suite("SoundMessenger: starting, failing and stopping")
struct SoundMessengerLifecycleTests {
    @Test("Sound trouble ends the messenger once, and lets go of the sound")
    func soundTrouble() async throws {
        let sound = ScriptedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        try await messenger.start()
        #expect(await messenger.update())
        sound.trouble = "unplugged"
        #expect(await messenger.update() == false)
        #expect(await messenger.update() == false)
        #expect(sound.detached == 1)
        await messenger.stop()
        let events = await Reader(messenger).task.value
        #expect(events == [.failed(.soundStopped("unplugged")), .stopped])
    }

    @Test("A messenger whose events nobody reads ends, and says why after them")
    func eventsNotRead() async throws {
        let queue = EventQueue()
        let sound = ScriptedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound, queue: queue)
        try await messenger.start()
        let event = SoundMessenger.Event.peerFound(.init(id: 1))
        for _ in 0..<SoundMessenger.maxUnreadEvents { queue.add(event) }
        #expect(await messenger.update())
        queue.add(event)
        #expect(await messenger.update() == false)
        #expect(sound.detached == 1)
        let events = await Reader(messenger).task.value
        #expect(events.count == SoundMessenger.maxUnreadEvents + 3)
        #expect(events.suffix(3) == [event, .failed(.eventsNotRead), .stopped])
    }

    @Test("A refused microphone leaves the messenger ready for another try")
    func refusedMicrophone() async throws {
        let sound = ScriptedSound()
        sound.refusal = .microphoneRefused
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        await #expect(throws: SoundMessenger.StartError.microphoneRefused) { try await messenger.start() }
        sound.refusal = nil
        try await messenger.start()
        await #expect(throws: SoundMessenger.StartError.alreadyStarted) { try await messenger.start() }
    }

    @Test("Stopping one that never started ends its events")
    func stopUnstarted() async {
        let messenger = SoundMessenger(configuration: .init(), sound: ScriptedSound())
        await messenger.stop()
        await messenger.stop()
        #expect(await Reader(messenger).task.value == [.stopped])
    }

    @Test("Stopping while the person is asked for the microphone opens nothing")
    func stopWhileAsking() async throws {
        let sound = ScriptedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        sound.whileAsking = { [weak messenger] in await messenger?.stop() }
        try await messenger.start()
        #expect(sound.attached == 0)
        #expect(await Reader(messenger).task.value == [.stopped])
    }

    @Test("A start cancelled while the sound opens closes it again")
    func cancelledOpening() async throws {
        let sound = ScriptedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        sound.whileOpening = { withUnsafeCurrentTask { $0?.cancel() } }
        let start = Task { try await messenger.start() }
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(sound.attached == 1 && sound.detached == 1)
        sound.whileOpening = nil
        try await messenger.start()
        #expect(sound.attached == 2 && sound.detached == 1)
    }

    @Test("A cancelled start opens nothing and can be tried again")
    func cancelledStart() async throws {
        let sound = ScriptedSound()
        let messenger = SoundMessenger(configuration: .init(), sound: sound)
        sound.whileAsking = { withUnsafeCurrentTask { $0?.cancel() } }
        let start = Task { try await messenger.start() }
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(sound.attached == 0)
        sound.whileAsking = nil
        try await messenger.start()
        #expect(sound.attached == 1)
    }

    @Test("An impossible message limit is refused", arguments: [0, -1, 65_537])
    func impossibleLimit(bytes: Int) async {
        let messenger = SoundMessenger(
            configuration: .init(maxMessageBytes: bytes), sound: ScriptedSound())
        await #expect(throws: SoundMessenger.StartError.self) { try await messenger.start() }
    }

    #if !os(macOS)
        @Test("Without a sound adapter, start says so")
        func noAdapter() async {
            await #expect(throws: SoundMessenger.StartError.notSupportedHere) {
                try await SoundMessenger().start()
            }
        }
    #endif

    @Test("The link's endings become outcomes that never claim too much")
    func outcomes() {
        func ending(_ outcome: UInt32, _ reason: UInt32 = CYRINX_LINK_REASON_NONE) -> SoundMessenger.Outcome {
            MessengerLink.outcome(outcome, reason)
        }
        #expect(ending(CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED) == .delivered)
        #expect(ending(CYRINX_LINK_OUTCOME_UNCONFIRMED) == .unconfirmed)
        let partial = CYRINX_LINK_OUTCOME_PARTIAL
        #expect(ending(partial) == .notDelivered(.incomplete))
        #expect(ending(partial, CYRINX_LINK_REASON_RETRIES_EXHAUSTED) == .notDelivered(.incomplete))
        #expect(ending(partial, CYRINX_LINK_REASON_REMOTE_REFUSED) == .notDelivered(.refused))
        let cancelled = CYRINX_LINK_OUTCOME_CANCELLED
        #expect(ending(cancelled, CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER) == .cancelled)
        #expect(ending(cancelled, CYRINX_LINK_REASON_CANCEL_DURING_RENDER) == .unconfirmed)
        #expect(ending(cancelled, CYRINX_LINK_REASON_CANCEL_AFTER_RENDER) == .unconfirmed)
        let failed = CYRINX_LINK_OUTCOME_FAILED
        #expect(ending(failed, CYRINX_LINK_REASON_REMOTE_REFUSED) == .notDelivered(.refused))
        #expect(ending(failed, CYRINX_LINK_REASON_CONNECTION_ENDED) == .notDelivered(.connectionEnded))
        #expect(ending(failed, CYRINX_LINK_REASON_ENGINE) == .notDelivered(.other(CYRINX_LINK_REASON_ENGINE)))
    }
}

@Suite("SoundMessenger: unread events")
struct EventQueueTests {
    @Test("Events come in order, received messages are counted, and the end comes last")
    func order() async {
        let queue = EventQueue()
        let connection = SoundMessenger.Connection(id: 1, peer: .init(id: 0x0A), owner: UUID())
        queue.add(.connected(connection))
        queue.add(.received(Data([1]), from: connection))
        #expect(queue.count == 2 && queue.messages == 1)
        queue.finish()
        queue.add(.stopped)  // too late
        #expect(await queue.next() == .connected(connection))
        #expect(await queue.next() == .received(Data([1]), from: connection))
        #expect(queue.messages == 0)
        #expect(await queue.next() == nil)
        #expect(connection.peer.description == "0000000a")
    }

    @Test("A cancelled reader stops waiting, and nothing is lost")
    func cancelledReader() async {
        let queue = EventQueue()
        let reader = Task { await queue.next() }
        reader.cancel()
        #expect(await reader.value == nil)
        queue.add(.stopped)
        let late = Task { () async -> SoundMessenger.Event? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await queue.next()
        }
        #expect(await late.value == nil)
        #expect(await queue.next() == .stopped)
    }

    @Test("A cancelled second read does not end the first")
    func overlappingReads() async {
        let queue = EventQueue()
        let first = Task { await queue.next() }
        while !queue.hasReader { await Task.yield() }
        let second = Task { () async -> SoundMessenger.Event? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await queue.next()
        }
        #expect(await second.value == nil)
        queue.add(.stopped)
        #expect(await first.value == .stopped)
    }
}

extension SoundMessenger {
    /// Queues one message after another without a pause, until one is refused.
    fileprivate func sendUntilRefused(on connection: Connection) -> (accepted: Int, refusal: (any Error)?) {
        for number in 0..<100 {
            do { try send(Data([UInt8(number)]), on: connection) } catch { return (number, error) }
        }
        return (100, nil)
    }
}

/// What the messenger makes of events that its link sends only when something went wrong.
@Suite("SoundMessenger: refused messages and lost events")
struct MessengerRecordTests {
    private let queue = EventQueue()

    /// A record with messages under the command numbers 1, 2 and so on, and a link that was never started.
    private func record(sending ids: [SoundMessenger.SendID]) throws -> (MessengerRecord, MessengerLink) {
        var record = MessengerRecord(queue: queue, maxUnread: 16)
        for (index, id) in ids.enumerated() { record.sends[UInt64(index) + 1] = .init(id: id) }
        record.startCommand = 100
        return (record, try MessengerLink(configuration: .init(), channels: 1))
    }

    private func events() async -> [SoundMessenger.Event] {
        var all: [SoundMessenger.Event] = []
        while let event = await queue.next() { all.append(event) }
        return all
    }

    @Test("A message that the link refuses ends undelivered, once, and the others go on")
    func refusedSend() async throws {
        let ids = [SoundMessenger.SendID(), SoundMessenger.SendID()]
        var (record, link) = try record(sending: ids)
        let refused = MessengerLink.Event.refused(command: 1, reason: CYRINX_LINK_REASON_NOT_CONNECTED)
        #expect(record.handle(refused, link) == nil)
        #expect(record.handle(refused, link) == nil)
        #expect(!record.isSending(ids[0]) && record.isSending(ids[1]))
        record.end(nil, link)
        let first = SoundMessenger.Event.sent(ids[0], .notDelivered(.connectionEnded))
        #expect(await events() == [first, .sent(ids[1], .cancelled), .stopped])
    }

    @Test("A link that refuses to start ends the messenger")
    func refusedStart() throws {
        var (record, link) = try record(sending: [])
        let failure = record.handle(.refused(command: 100, reason: CYRINX_LINK_REASON_LIFECYCLE), link)
        #expect(failure == .link("it refused to start"))
    }

    @Test("After lost events a message is unconfirmed: it may have been played", arguments: [true, false])
    func lostEvents(lost: Bool) async throws {
        let id = SoundMessenger.SendID()
        var (record, link) = try record(sending: [id])
        var failure: SoundMessenger.Failure? = .link("something else")
        if lost { failure = record.handle(.eventsLost, link) }
        let reported = try #require(failure)
        record.end(reported, link)
        let outcome: SoundMessenger.Outcome = lost ? .unconfirmed : .notDelivered(.connectionEnded)
        #expect(await events() == [.sent(id, outcome), .failed(reported), .stopped])
    }

    @Test("An eighth message on its way is refused, and the seven before it arrive", .timeLimit(.minutes(10)))
    func tooManyWaiting() async throws {
        let (a, b) = SoundMessenger.pair()
        let (atA, atB) = (Reader(a), Reader(b))
        try await a.start()
        try await b.start()
        let toB = try await atA.connection()
        let (accepted, refusal) = await a.sendUntilRefused(on: toB)
        #expect(accepted == SoundMessenger.maxWaiting)
        #expect(refusal as? SoundMessenger.SendError == .tooManyWaiting)
        for number in 0..<accepted {
            #expect(try await atB.message() == Data([UInt8(number)]))
            #expect(try await atA.outcome() == .delivered)
        }
        await a.stop(goodbyeWithin: 0)
        await b.stop(goodbyeWithin: 0)
    }
}

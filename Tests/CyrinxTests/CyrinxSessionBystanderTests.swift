import CCyrinx
import Testing

/// A third device within earshot of two that are connected. It can reach neither, and whatever it plays may
/// cover one of their messages (docs/SESSION_ENGINE.md, "Bystanders").
@Suite("A device beside two that are connected")
struct CyrinxSessionBystanderTests {
    /// Nodes 0 and 1 are connected and node 2 knows of node 0; the time is a whole number of quarter seconds.
    private final class Room {
        let air: VirtualAir
        var tick: UInt64 = 0

        init(seed: UInt64) throws {
            air = try VirtualAir(count: 3, seed: seed, faults: AirFaults()) { _, config in
                config.peer_expiry_ticks = 90_000
            }
            for node in 0..<3 { air.start(node, at: 0) }
            try wait { self.peer(1, seenBy: 0) != nil && self.peer(0, seenBy: 2) != nil }
            let handle = try #require(peer(1, seenBy: 0))
            air.command(0, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = handle }
            try wait { self.isActive(0) && self.isActive(1) }
        }

        func peer(_ other: Int, seenBy node: Int) -> UInt64? {
            let id = air.nodes[other].snapshot().local_wire_id
            return air.nodes[node].peers().first { $0.wire_id == id }?.handle
        }

        /// When `node` last published something about `other`.
        func observed(_ other: Int, by node: Int) -> UInt64 {
            let id = air.nodes[other].snapshot().local_wire_id
            return air.nodes[node].peers().first { $0.wire_id == id }?.observed_at ?? 0
        }

        func isActive(_ node: Int) -> Bool {
            air.nodes[node].snapshot().connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
        }

        func wait(limit: UInt64 = 400_000, _ done: () -> Bool) throws {
            let end = tick + limit
            while !done() {
                tick += 250
                try #require(tick < end)
                air.run(until: tick)
            }
        }

        func sent(by node: Int, type: UInt8, from start: UInt64) -> [VirtualAir.Frame] {
            air.frames.filter { $0.sender == node && $0.start >= start && wireType($0.bytes) == type }
        }
    }

    @Test("It announces itself, but seldom, while it hears them take turns; then as often as before")
    func beaconsSeldom() throws {
        for seed in testSeeds(20) {
            let room = try Room(seed: seed)
            let connected = room.tick
            room.tick += 600_000
            room.air.run(until: room.tick)
            let during = room.sent(by: 2, type: 1, from: connected).count
            #expect((15...28).contains(during), "seed \(seed): \(during) in ten minutes")

            let connection = room.air.nodes[0].snapshot().connection.id
            room.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = connection }
            try room.wait { !room.isActive(0) && !room.isActive(1) }
            let parted = room.tick
            room.tick += 600_000
            room.air.run(until: room.tick)
            let after = room.sent(by: 2, type: 1, from: parted).count
            #expect(after > 45, "seed \(seed): \(after) in the ten minutes after")
        }
    }

    /// Its old peer goes on offering turns to the wire id it had before it restarted.
    @Test("Hearing only one of the two changes nothing")
    func oneSideIsNotAConversation() throws {
        func beacons(_ message: [UInt8]?) throws -> [UInt64] {
            let air = try VirtualAir(count: 1, seed: 3, faults: AirFaults())
            air.start(0, at: 0)
            air.run(until: 1)
            let epoch = air.nodes[0].snapshot().epoch
            for start in stride(from: UInt64(5_000), to: 300_000, by: 9_000) {
                let event = VirtualAir.Event.deliver(message ?? [], epoch: epoch, airtime: 1_100)
                air.schedule(at: start, node: 0, event: event)
            }
            air.run(until: 300_000)
            return air.frames.map(\.start)
        }
        let grant = makeTurn(tag: 5, sequence: 9, lease: 20, from: 0x1111_1111, to: 0x2222_2222)
        let heard = try beacons(grant)
        #expect(try heard == beacons(nil) && heard.count > 15, "\(heard.count)")
    }

    @Test("It stops asking for a connection once it hears that device take turns with another")
    func givesUpOnATakenDevice() throws {
        let seeds = testSeeds(20)
        var requests = 0
        for seed in seeds {
            let room = try Room(seed: seed)
            let asked = room.tick
            let target = try #require(room.peer(0, seenBy: 2))
            room.air.command(2, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = target }
            try room.wait {
                room.air.nodes[2].snapshot().connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue
            }
            requests += room.sent(by: 2, type: 2, from: asked).count
            #expect(room.isActive(0) && room.isActive(1), "seed \(seed)")
            // Free again, the device is reported at its next beacon, and can be reached.
            #expect(
                room.air.nodes[2].snapshot().connection.reason
                    == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
            let connection = room.air.nodes[0].snapshot().connection.id
            room.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = connection }
            try room.wait { !room.isActive(0) }
            let freed = room.tick
            try room.wait { room.observed(0, by: 2) > freed }
            let free = try #require(room.peer(0, seenBy: 2))
            room.air.command(2, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = free }
            try room.wait { room.isActive(2) && room.isActive(0) }
        }
        // An idle turn is offered every eight seconds, and a request may cover it. Unanswered, eight are sent.
        #expect(requests <= 4 * seeds.count, "\(requests) requests")
    }

    /// Its answer may already be on the air when an older turn of its is read, late.
    @Test("An acceptance still counts after the attempt was given up", arguments: [true, false])
    func anAcceptanceOnItsWayCounts(requestSent: Bool) throws {
        let pair = try giveUp(requestSent: requestSent)
        pair.engine.now += 10_300  // two latencies and two control messages are 10,400
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
    }

    @Test(
        "Without one it asks no more and soon fails, also when it would retry late", arguments: [true, false])
    func givingUpEndsSoon(requestSent: Bool) throws {
        for retry in [UInt64(3_000), 300_000] {
            let pair = try giveUp(requestSent: requestSent) { $0.establish_retry_ticks = retry }
            let sent = pair.engine.now
            var requests = 0
            while pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
                try #require(pair.engine.now < sent + 400_000)
                if let bytes = pair.note(pair.engine.fireTimer()) {
                    requests += wireType(bytes) == 2 ? 1 : 0
                    pair.done()
                }
            }
            #expect(requests == 0)
            #expect(pair.engine.now - sent <= (retry == 3_000 ? 10_500 : 53_200), "\(pair.engine.now - sent)")
            #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
        }
    }

    /// An endpoint that hears the device it asks take turns with another, after its request ended or during it.
    private func giveUp(
        requestSent: Bool, configure: (inout cyrinx_session_config_t) -> Void = { _ in }
    ) throws -> HandPair {
        let pair = try HandPair(configure: configure)
        _ = try #require(pair.connect())
        if requestSent { pair.done() }
        pair.hear(makeTurn(tag: 5, sequence: 9, lease: 20, from: 0x99, to: pair.peerId))
        pair.hear(makeTurn(tag: 5, sequence: 9, lease: 20, from: pair.peerId, to: 0x99))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        if !requestSent { pair.done() }
        return pair
    }

    private struct Sound {
        let start: UInt64
        /// When the host reports it after its start: once it has found the frame.
        var noticed: UInt64 = 200
        var airtime: UInt64 = 1_100
        /// When it is read after its end, or nil for a sound that never is.
        let read: UInt64?
    }

    /// When a responder repeats its unanswered text, counted from the first, with these sounds.
    private func secondTry(_ sounds: [Sound]) throws -> UInt64 {
        let link = try flaggedLink(seed: 14, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_RESPONDER)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        let returns = link.air.frames.filter { wireType($0.bytes) == 6 }.count
        link.run(until: link.air.now + 60_000) {
            link.air.frames.filter { wireType($0.bytes) == 6 }.count > returns + 1
        }
        link.run(until: link.air.now + 6_000) { false }
        let at = link.air.now
        link.send(node, [5], reliable: true)
        link.air.dropFrame = { _, _, _ in true }  // so nothing but its own second try can be heard
        let epoch = link.nodes[node].snapshot().epoch
        let beacon = makeBeacon(sender: 0x7777_7777, nonce: 9)
        for sound in sounds {
            let heard = VirtualAir.Event.deliver([], epoch: epoch, airtime: sound.airtime)
            link.air.schedule(at: at + sound.start + sound.noticed, node: node, event: heard)
            guard let late = sound.read else { continue }
            let read = VirtualAir.Event.deliver(beacon, epoch: epoch, airtime: sound.airtime)
            link.air.schedule(at: at + sound.start + sound.airtime + late, node: node, event: read)
        }
        link.run(until: at + 60_000) { false }
        let texts = link.air.frames.filter { $0.start >= at && wireType($0.bytes) == 11 }
        try #require(texts.count > 1, "never repeated")
        return texts[1].start - texts[0].start
    }

    @Test("Its beacons do not hold back a responder that repeats its text, also when read a little late")
    func beaconsDoNotHoldBackASecondTry() throws {
        let undisturbed = try secondTry([])
        for late in [UInt64(0), 1, 150] {
            let beacons = stride(from: UInt64(2_000), to: 60_000, by: 3_000).map {
                Sound(start: $0, read: late)
            }
            let after = try secondTry(beacons)
            #expect(after < undisturbed + 3_000, "read \(late) late: \(after), else \(undisturbed)")
        }
    }

    /// The first of the two may have been the peer, whose answer must not be talked over.
    @Test("A sound that nobody could read holds it back as before, also with a beacon right after it")
    func anUnreadSoundStillCounts() throws {
        let start = try secondTry([]) - 1_300
        for noticed in [UInt64(0), 200, 1_000] {
            // Its end as reported, the latency and one control message.
            let unread = Sound(start: start, noticed: noticed, read: nil)
            let answered = start + noticed + 1_100 + 5_200
            let alone = try secondTry([unread])  // later if a beacon of its own is due just then
            #expect(alone >= answered)
            for gap in [UInt64(0), 1, 400] {
                let after = try secondTry([unread, Sound(start: start + 1_100 + gap, read: 0)])
                #expect(
                    (answered...max(alone, answered + 100)).contains(after),
                    "noticed after \(noticed), \(gap) apart: \(after), not \(answered)")
            }
        }
    }

    /// A long sound is reported again while it lasts, here just before the beacon that follows it begins.
    @Test("Reading a beacon does not take back the end of a long sound before it")
    func aLongUnreadSoundCountsToItsEnd() throws {
        let start = try secondTry([]) - 1_500
        let long = [0, 1_100].map { Sound(start: start, noticed: $0, airtime: 1_160, read: nil) }
        let after = try secondTry(long + [Sound(start: start + 1_160, read: 0)])
        #expect(after >= start + 1_160 + 5_200, "\(after), it ended at \(start + 1_160)")
    }
}

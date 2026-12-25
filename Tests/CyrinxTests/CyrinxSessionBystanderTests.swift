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
            let connection = room.air.nodes[0].snapshot().connection.id
            room.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = connection }
            try room.wait { !room.isActive(0) && room.peer(0, seenBy: 2) != nil }
            let free = try #require(room.peer(0, seenBy: 2))
            room.air.command(2, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = free }
            try room.wait { room.isActive(2) && room.isActive(0) }
        }
        // An idle turn is offered every eight seconds, and a request may cover it. Unanswered, eight are sent.
        #expect(requests <= 4 * seeds.count, "\(requests) requests")
    }

    @Test("Its beacons do not hold back a responder that waits for an answer to repeat its text")
    func beaconsDoNotHoldBackASecondTry() throws {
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
        // A stranger's beacon every three seconds: first its sound, then what it says.
        let epoch = link.nodes[node].snapshot().epoch
        let beacon = makeBeacon(sender: 0x7777_7777, nonce: 9)
        for start in stride(from: at + 2_000, to: at + 60_000, by: 3_000) {
            link.air.schedule(at: start, node: node, event: .deliver([], epoch: epoch, airtime: 1_100))
            link.air.schedule(
                at: start + 1_100, node: node, event: .deliver(beacon, epoch: epoch, airtime: 1_100))
        }
        link.run(until: at + 50_000) { false }
        let texts = link.air.frames.filter { $0.start >= at && wireType($0.bytes) == 11 }
        #expect(
            texts.count == 2 && texts.last.map { $0.start < at + 15_000 } ?? false, "\(texts.map(\.start))")
    }
}

import CCyrinx
import Testing

/// A target that read a connection request answers it and sends no more beacons, so a beacon that comes
/// after the answer was due says that the request was lost (docs/SESSION_ENGINE.md, "Association").
@Suite("A connection request is lost")
struct CyrinxSessionLostRequestTests {
    /// The ticks from the end of the first request to the start of the second; the target's beacon ends
    /// `beacon` ticks after the first.
    private static func repeated(beacon: UInt64?, othersTalk: Bool = false, seed: UInt64) throws -> UInt64 {
        let pair = try HandPair { config in
            config.random_seed = seed
            config.establish_retry_ticks = 8_000  // so that the ordinary repeat is well after the beacon
        }
        if othersTalk {
            pair.hear(makeTurn(tag: 9, sequence: 1, lease: 13, from: 0x55, to: 0x66))
            pair.hear(makeTurn(tag: 9, sequence: 1, lease: 0, from: 0x66, to: 0x55).returned())
        }
        _ = try #require(pair.connect())
        pair.done(at: pair.engine.now + 1_100)
        let asked = pair.engine.now
        if let beacon {
            pair.engine.now = asked + beacon
            pair.hear(makeBeacon(sender: pair.peerId, nonce: 7, flags: 1))
        }
        while pair.inFlight == nil { pair.fire() }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        return pair.engine.now - asked
    }

    @Test("It is repeated soon after the target's next beacon", arguments: testSeeds(20))
    func repeatedAfterABeacon(seed: UInt64) throws {
        let ordinary = try Self.repeated(beacon: nil, seed: seed)
        #expect(ordinary >= 8_000 && ordinary <= 16_000)
        let soon = try Self.repeated(beacon: 6_000, seed: seed)
        #expect(soon >= 6_000 && soon <= 12_500, "\(soon)")
    }

    /// It may have begun before the request was read, and the answer follows it.
    @Test("A beacon right after the request changes nothing", arguments: testSeeds(20))
    func aBeaconUnderway(seed: UInt64) throws {
        let ordinary = try Self.repeated(beacon: nil, seed: seed)
        #expect(try Self.repeated(beacon: 2_000, seed: seed) >= min(ordinary, 8_000))
    }

    @Test("While two others talk it waits as before", arguments: testSeeds(20))
    func othersTalk(seed: UInt64) throws {
        #expect(try Self.repeated(beacon: 6_000, othersTalk: true, seed: seed) >= 8_000)
    }
}

import CCyrinx
import Foundation
import Testing

/// Damages one block of every bulk frame a link hands to its engine, after the real decoder ran:
/// it flips bits inside the block and marks it invalid, which is what the decoder reports for a
/// block whose CRC failed. Block `frame % blocks` of the n-th frame is the one damaged, so every
/// segment position is eventually hit.
final class BlockDamage {
    private(set) var frames = 0
    private(set) var damaged = 0
    var enabled = true

    func attach(to endpoint: LinkEndpoint) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        _ = cyrinx_link_set_rx_filter(
            endpoint.link,
            { context, payload, validity, blocks, blockBytes in
                guard let context, let payload, let validity, blocks > 0 else { return }
                let damage = Unmanaged<BlockDamage>.fromOpaque(context).takeUnretainedValue()
                damage.apply(payload, validity, Int(blocks), Int(blockBytes))
            }, context)
    }

    fileprivate func apply(
        _ payload: UnsafeMutablePointer<UInt8>, _ validity: UnsafeMutablePointer<UInt8>, _ blocks: Int,
        _ blockBytes: Int
    ) {
        defer { frames += 1 }
        guard enabled else { return }
        let block = frames % blocks
        for k in stride(from: 3, to: blockBytes, by: 37) {
            payload[block * blockBytes + k] ^= 0x5A
        }
        validity[block] = 0
        damaged += 1
    }
}

/// Run a started pair until `done` holds, sending `fromA` and `fromB` once connected.
@discardableResult
func runConnected(
    _ pair: LinkVirtualChannel, fromA: [UInt8]?, fromB: [UInt8]?, flags: UInt32 = 0, seconds: Double,
    until done: () -> Bool
) -> Bool {
    pair.a.start()
    pair.b.start()
    var sentA = fromA == nil
    var sentB = fromB == nil
    return pair.run(seconds: seconds) {
        if !sentA && pair.a.isConnected, let fromA {
            pair.a.send(fromA, flags: flags)
            sentA = true
        }
        if !sentB && pair.b.isConnected, let fromB {
            pair.b.send(fromB, flags: flags)
            sentB = true
        }
        return sentA && sentB && done()
    }
}

extension LinkEndpoint {
    func disconnectCommand() -> UInt64 {
        var command: UInt64 = 0
        _ = cyrinx_link_disconnect(link, &command)
        return command
    }
}

@Suite("Live link over the session engine: loss and reliable delivery")
struct CyrinxLinkEngineTests {
    @Test(
        "With one block damaged in every frame, reliable delivery is hash-correct both ways",
        arguments: ControlSound.allCases)
    func reliableSurvivesOneBlockPerFrame(sound: ControlSound) throws {
        let configure: (inout cyrinx_link_config_t) -> Void = {
            sound.apply(&$0)
            $0.max_message_bytes = 65536
        }
        let pair = try makeLinkPair(seed: 21, configureA: configure, configureB: configure)
        let damageA = BlockDamage()
        let damageB = BlockDamage()
        damageA.attach(to: pair.a)
        damageB.attach(to: pair.b)
        // Four frames' worth from each end: profile 12 from A, profile 14 from B.
        let fromA = linkTestPayload(4 * linkFragmentCapacity(12) - 100, seed: 1)
        let fromB = linkTestPayload(4 * linkFragmentCapacity(14) - 100, seed: 2)
        let done = runConnected(pair, fromA: fromA, fromB: fromB, seconds: 900) {
            pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
                && !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        }
        #expect(
            done, "A: \(pair.a.events.suffix(4).map(describe)) B: \(pair.b.events.suffix(4).map(describe))")
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        // Every bulk frame each end heard had a damaged block, and the loss was real.
        #expect(damageA.damaged == damageA.frames && damageA.frames >= 4)
        #expect(damageB.damaged == damageB.frames && damageB.frames >= 4)
        // Bulk frames needed beyond the first pass, within frames_per_turn * max_rounds (4 * 16).
        print(
            "reliable one-block loss: B heard \(damageB.frames) frames from A (4 needed), "
                + "A heard \(damageA.frames) frames from B (4 needed), audio \(pair.position / 48000) s")
        #expect(damageB.frames <= 64 && damageA.frames <= 64)
    }

    @Test("20,000 bytes each way with one block damaged in every frame: the bench's large message")
    func twentyKilobytesEachWay() throws {
        let pair = try makeLinkPair(
            seed: 25, configureA: { $0.max_message_bytes = 32768 },
            configureB: { $0.max_message_bytes = 32768 })
        let damageA = BlockDamage()
        let damageB = BlockDamage()
        damageA.attach(to: pair.a)
        damageB.attach(to: pair.b)
        let fromA = linkTestPayload(20000, seed: 5)
        let fromB = linkTestPayload(20000, seed: 6)
        let done = runConnected(pair, fromA: fromA, fromB: fromB, seconds: 900) {
            pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
                && !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        }
        #expect(
            done, "A: \(pair.a.events.suffix(4).map(describe)) B: \(pair.b.events.suffix(4).map(describe))")
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        print(
            "20 kB each way, one block damaged per frame: B heard \(damageB.frames) frames from A "
                + "(2 needed), A heard \(damageA.frames) frames from B (8 needed), "
                + "audio \(pair.position / 48000) s")
    }

    @Test("With one block damaged in every frame, best effort reports partial and never delivers")
    func bestEffortNeverFalselyDelivers() throws {
        let pair = try makeLinkPair(
            seed: 22, configureA: { $0.max_message_bytes = 40000 },
            configureB: {
                $0.max_message_bytes = 40000
                $0.reassembly_timeout_ticks = 20000
            })
        let damageB = BlockDamage()
        damageB.attach(to: pair.b)
        let fromA = linkTestPayload(2 * linkFragmentCapacity(12), seed: 3)
        let done = runConnected(
            pair, fromA: fromA, fromB: nil, flags: CYRINX_LINK_SEND_BEST_EFFORT, seconds: 300
        ) {
            pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        }
        #expect(
            done, "A: \(pair.a.events.suffix(4).map(describe)) B: \(pair.b.events.suffix(4).map(describe))")
        let out = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        #expect(out.outcome == CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE, "\(describe(out))")
        let inbound = try #require(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).first)
        #expect(
            inbound.outcome == CYRINX_LINK_OUTCOME_PARTIAL || inbound.outcome == CYRINX_LINK_OUTCOME_FAILED,
            "\(describe(inbound))")
        #expect(inbound.fragments_valid < inbound.fragments_total)
        #expect(!pair.b.events.contains { $0.outcome == CYRINX_LINK_OUTCOME_RECEIVED })
        #expect(!pair.a.events.contains { $0.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED })
        #expect(pair.b.snapshot().mailbox_count == 0)
        var transfer: UInt64 = 0
        #expect(cyrinx_link_mailbox_peek(pair.b.link, &transfer, nil) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(damageB.damaged >= 2)
    }

    @Test("A lost final receipt does not turn a delivered message into a failure")
    func lostReceiptIsAskedForAgain() throws {
        let pair = try makeLinkPair(seed: 23)
        let fromA = linkTestPayload(600, seed: 4)
        pair.a.start()
        pair.b.start()
        var sent = false
        var dropStart: Int?
        var dropEnd: Int?
        var heardSound = false
        var zeros = 0
        var scanned = 0
        let done = pair.run(seconds: 400) {
            if !sent && pair.a.isConnected {
                pair.a.send(fromA)
                sent = true
            }
            if dropStart == nil, pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).first != nil {
                // B holds the whole message; its next transmission is the receipt. Silence
                // everything B plays from here until its first transmission has ended.
                dropStart = pair.position
                scanned = pair.position
                pair.lostSpansFromB = [pair.position..<Int.max]
            }
            if let start = dropStart, dropEnd == nil {
                let rendered = pair.b.rendered
                while scanned < rendered.count {
                    if rendered[scanned] != 0 {
                        heardSound = true
                        zeros = 0
                    } else if heardSound {
                        zeros += 1
                        if zeros >= 4000 {
                            dropEnd = scanned
                            pair.lostSpansFromB = [start..<scanned]
                            break
                        }
                    }
                    scanned += 1
                }
            }
            return sent && pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
        }
        #expect(
            done, "A: \(pair.a.events.suffix(4).map(describe)) B: \(pair.b.events.suffix(4).map(describe))")
        let start = try #require(dropStart)
        let end = try #require(dropEnd)
        #expect(end - start > linkProfileSizes(14).frameSamples / 2, "a whole frame of B's was silenced")
        let out = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        #expect(out.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED, "\(describe(out))")
        let received = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND)
        #expect(received.count == 1, "one mailbox entry, one received outcome")
        #expect(pair.b.claim(try #require(received.first).transfer) == fromA)
    }

    @Test("A disconnect closes this end and tells the peer, which reports a remote close")
    func disconnectClosesBothEnds() throws {
        let pair = try makeLinkPair(seed: 24)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected })
        var command: UInt64 = 0
        #expect(cyrinx_link_disconnect(pair.a.link, &command) == CYRINX_STATUS_OK)
        let closed = pair.run(seconds: 120) {
            pair.a.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil
                && pair.b.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil
        }
        #expect(
            closed, "A: \(pair.a.events.suffix(3).map(describe)) B: \(pair.b.events.suffix(3).map(describe))")
        #expect(
            pair.a.connection(CYRINX_LINK_CONNECTION_CLOSED)?.value
                == UInt64(CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue))
        #expect(pair.b.connection(CYRINX_LINK_CONNECTION_CLOSED)?.reason == CYRINX_LINK_REASON_REMOTE_CLOSE)
        // With nothing live, a second disconnect is refused.
        let again = pair.a.disconnectCommand()
        pair.run(seconds: 0.1)
        #expect(
            pair.a.events.contains {
                $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && $0.command == again
                    && $0.reason == CYRINX_LINK_REASON_NOT_CONNECTED
            })
    }

    @Test(
        "Two seeds give byte-identical runs, each repeatable",
        arguments: testCases([31, 32] as [UInt64]) { $0 == 31 })
    func repeatable(seed: UInt64) throws {
        func run() throws -> ([String], [Float]) {
            let pair = try makeLinkPair(seed: seed)
            let damage = BlockDamage()
            damage.attach(to: pair.b)
            runConnected(pair, fromA: linkTestPayload(3000, seed: seed), fromB: nil, seconds: 200) {
                pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
            }
            return (
                pair.a.events.map(describe) + pair.b.events.map(describe), pair.a.rendered + pair.b.rendered
            )
        }
        let first = try run()
        let second = try run()
        #expect(first.0 == second.0)
        #expect(first.1 == second.1)
        #expect(first.0.contains { $0.contains("transfer state=6 outcome=2") })
    }
}

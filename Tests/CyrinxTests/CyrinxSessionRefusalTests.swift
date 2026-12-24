import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// A beacon of a peer that speaks only the wire versions `versions`.
private func makeBeacon(sender: UInt32, versions: ClosedRange<UInt8>) -> [UInt8] {
    var bytes = Array(makeBeacon(sender: sender, nonce: 7).dropLast(2))
    bytes[1] = versions.lowerBound << 4 | versions.upperBound
    let crc = sessionCRC16(bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

/// How a session refuses or gives up: outcomes a host sees rarely, and which a
/// coverage run found that no test reached.
@Suite struct CyrinxSessionRefusalTests {
    @Test("A peer that speaks only other wire versions is neither called nor answered")
    func anotherWireVersionIsRefusedBothWays() throws {
        let mismatch = CYRINX_SESSION_REASON_VERSION_MISMATCH.rawValue
        for versions in [UInt8(1)...1, 3...4] {
            let calling = try HandPair(heard: false)
            calling.hear(makeBeacon(sender: calling.peerId, versions: versions))
            if calling.inFlight != nil { calling.done() }
            let peer = try #require(calling.engine.peers().first)
            let refused = calling.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
            #expect(refused.status == CYRINX_STATUS_ERR_UNSUPPORTED && refused.reason == mismatch)
            #expect(calling.connection.id == 0 && calling.inFlight == nil)

            let called = try HandPair(heard: false)
            called.hear(makeBeacon(sender: called.peerId, versions: versions))
            if called.inFlight != nil { called.done() }
            called.hear(
                makeAssociation(request: true, sender: called.peerId, target: called.local, tag: 0x10_0001))
            #expect(called.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
            #expect(called.connection.reason == mismatch)
            #expect(called.inFlight == nil, "no acceptance is sent")
        }
        // A range that includes ours is fine.
        let pair = try HandPair(heard: false)
        pair.hear(makeBeacon(sender: pair.peerId, versions: 1...3))
        if pair.inFlight != nil { pair.done() }
        #expect(pair.connect()?.first == 0x22)
    }

    @Test("A request waits while the application has not seen how the last connection ended")
    func anInboundRequestDoesNotReplaceAnUnseenOutcome() throws {
        let pair = try HandPair()
        let cursor = pair.engine.subscribe().0.handle
        pair.activeInitiator()
        pair.hear(pair.turnIn(0, lease: 0, close: true))
        let ended = pair.engine.snapshot()
        #expect(ended.connection.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
        pair.engine.now += 3000
        func request(_ tag: UInt32) -> [UInt8] {
            makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: tag)
        }
        pair.hear(request(0x10_0001))
        #expect(pair.connection.id == ended.connection.id, "the outcome is still there to be read")
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
        #expect(pair.engine.snapshot().associations_ignored == ended.associations_ignored + 1)

        let seen = pair.engine.snapshot()
        #expect(
            pair.engine.acknowledge(cursor, epoch: seen.epoch, generation: seen.generation).status
                == CYRINX_STATUS_OK)
        pair.engine.now += 3000
        pair.hear(request(0x10_0001))  // the caller's retry
        #expect(pair.connection.id == ended.connection.id + 1)
        #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
    }

    /// An accepted inbound connection whose peer lends turns by hand.
    private func responder(_ configure: (inout cyrinx_session_config_t) -> Void = { _ in }) throws
        -> HandPair
    {
        let pair = try HandPair(configure: configure)
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x10_0001))
        for _ in 0..<4 where pair.inFlight == nil { pair.fire() }
        #expect(pair.inFlight != nil, "the acceptance")
        pair.done()
        return pair
    }

    @Test("A close that never gets a turn ends here in time, without speaking out of turn")
    func aCloseWithoutATurnEndsAtItsDeadline() throws {
        let pair = try responder()
        pair.hear(pair.turnIn(1, lease: 13))  // confirms the connection
        while pair.inFlight != nil { pair.done() }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        let asked = pair.engine.now
        let id = pair.connection.id
        pair.note(pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id })
        var fired = 0
        while pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSING.rawValue && fired < 20 {
            #expect(pair.inFlight == nil, "it has no turn to speak in")
            pair.fire()
            fired += 1
        }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue)
        #expect(pair.engine.now > asked && pair.engine.now - asked < 60_000)
    }

    @Test("A message whose turns are always too short ends unsent after a bounded number of them")
    func aResponderLentOnlyShortTurnsGivesUp() throws {
        let rounds = 3
        let pair = try responder { $0.max_rounds = UInt32(rounds) }
        pair.hear(pair.turnIn(1, lease: 13))
        while pair.inFlight != nil { pair.done() }
        let sent = pair.send(messageBytes(600, seed: 1))
        #expect(sent.status == CYRINX_STATUS_OK)
        func view() -> cyrinx_session_transfer_view_t? {
            pair.engine.transfers().first { $0.id == sent.handle }
        }
        var turns = 0
        while view()?.state != terminal && turns < 20 {
            turns += 1
            pair.engine.now += 1000
            pair.hear(pair.turnIn(UInt8(turns + 1), lease: 13))
            while let effect = pair.inFlight {
                let type = withUnsafeBytes(of: effect.control) { $0[0] & 0x0F }
                #expect(type == 6, "only the turn goes back: there is no room for the message")
                pair.done()
            }
        }
        // The first short turn asks for a full one; each one after that counts.
        #expect(turns == rounds + 2)
        let ended = try #require(view())
        #expect(ended.outcome == CYRINX_SESSION_OUTCOME_FAILED, "nothing was sent, so loss is certain")
        #expect(ended.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
    }

    @Test("Send and cancel refuse arguments that name nothing or mean nothing")
    func badSendAndCancelArgumentsAreRefused() throws {
        let link = try MessageLink(seed: 71)
        #expect(link.establish())
        let bytes: [UInt8] = [1, 2, 3]
        func send(_ change: (inout cyrinx_session_input_t) -> Void) -> SessionStep {
            bytes.withUnsafeBytes { raw in
                link.air.command(0, CYRINX_SESSION_INPUT_SEND) {
                    $0.handle = link.connection[0]
                    $0.data = raw.baseAddress
                    $0.data_len = UInt64(raw.count)
                    $0.arg0 = 14
                    $0.value = 256 << 32 | 11
                    change(&$0)
                }
            }
        }
        let unknownFlag = send { $0.arg1 = 1 << 31 }
        #expect(unknownFlag.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        let noBytes = send { $0.data = nil }
        #expect(noBytes.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(link.nodes[0].transfers().isEmpty)

        func cancel(_ node: Int, _ id: UInt64) -> SessionStep {
            link.air.command(node, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = id }
        }
        let unknown = cancel(0, 99)
        #expect(unknown.status == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(unknown.reason == CYRINX_SESSION_REASON_TRANSFER_UNKNOWN.rawValue)
        // A message being received is the sender's to cancel.
        link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 100_000) { !link.claimed[1].isEmpty }
        let inbound = try #require(link.nodes[1].transfers().first)
        #expect(cancel(1, inbound.id).status == CYRINX_STATUS_ERR_UNSUPPORTED)
        #expect(link.claimed[1] == [bytes])
    }

    @Test("A message claimed unseen is still reported after a restart, until acknowledged")
    func anUnseenClaimOutlivesARestart() throws {
        let link = try MessageLink(seed: 72)
        #expect(link.establish())
        let engine = link.nodes[1]
        let bytes = messageBytes(300, seed: 2)
        link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 100_000, drain: false) {
            engine.transfers().contains { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX != 0 }
        }
        let waiting = try #require(engine.transfers().first)
        link.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[0] }
        link.run(until: link.air.now + 100_000, drain: false) {
            engine.snapshot().connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue
        }
        // The application has seen everything up to here, then claims the message and restarts.
        let cursor = engine.subscribe().0.handle
        #expect(link.claim(1, waiting.id).1 == bytes)
        link.air.command(1, CYRINX_SESSION_INPUT_STOP) { _ in }
        link.run(until: link.air.now + 20_000, drain: false) {
            engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
        }
        let started = link.air.command(1, CYRINX_SESSION_INPUT_START) { _ in }
        #expect(started.status == CYRINX_STATUS_OK)
        let kept = engine.transfers()
        #expect(kept.map(\.id) == [waiting.id], "the cursor has not seen the claim yet")
        #expect(kept.allSatisfy { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX == 0 })

        // Acknowledged, it goes with the next restart.
        let now = engine.snapshot()
        engine.acknowledge(cursor, epoch: now.epoch, generation: now.generation)
        link.air.command(1, CYRINX_SESSION_INPUT_STOP) { _ in }
        link.run(until: link.air.now + 20_000, drain: false) {
            engine.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
        }
        let again = link.air.command(1, CYRINX_SESSION_INPUT_START) { _ in }
        #expect(again.status == CYRINX_STATUS_OK)
        #expect(engine.transfers().isEmpty)
    }
}

import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// A beacon of a peer that speaks only the wire versions `versions`.
private func makeBeacon(sender: UInt32, versions: ClosedRange<UInt8>) -> [UInt8] {
    var bytes = Array(makeBeacon(sender: sender, nonce: 7).dropLast(2))
    bytes[1] = versions.lowerBound << 4 | versions.upperBound
    let capabilities = sessionCRC16([bytes[1], 0])
    bytes.replaceSubrange(10..<12, with: [UInt8(capabilities >> 8), UInt8(capabilities & 0xFF)])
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
            #expect(calling.connection.id == 0 && refused.effects.isEmpty)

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
        #expect(pair.engine.snapshot().associations_ignored == ended.associations_ignored, "kept for now")

        let seen = pair.engine.snapshot()
        #expect(
            pair.engine.acknowledge(cursor, epoch: seen.epoch, generation: seen.generation).status
                == CYRINX_STATUS_OK)
        pair.engine.now += 3000
        pair.hear(request(0x10_0001))  // the caller's retry; the kept one is too old by now
        #expect(pair.engine.snapshot().associations_ignored == ended.associations_ignored + 1)
        #expect(pair.connection.id != 0 && pair.connection.id != ended.connection.id)
        #expect(pair.tag == 0x10_0001)
        #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
    }

    /// An accepted inbound connection whose peer lends turns by hand.
    private func responder(_ configure: (inout cyrinx_session_config_t) -> Void = { _ in }) throws
        -> HandPair
    {
        let pair = try HandPair(configure: configure)
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x10_0001))
        for _ in 0..<4 where pair.inFlight == nil { pair.fire() }
        let acceptance = try #require(pair.inFlight)
        #expect(withUnsafeBytes(of: acceptance.control) { $0[0] } == 0x23)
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
        // One lease of 24,576 ticks, one latency bound of 2,000 and two control airtimes of 3,200.
        let deadline = pair.engine.now + 24_576 + 2_000 + 2 * 3_200
        let id = pair.connection.id
        let closing = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }
        #expect(sentControl(closing) == nil, "it has no turn to speak in")
        while pair.engine.timerToken != 0 && pair.engine.timerDeadline < deadline {
            #expect(sentControl(pair.engine.fireTimer()) == nil)
        }
        pair.engine.now = deadline - 1
        let early = pair.engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = pair.engine.timerToken }
        #expect(sentControl(early) == nil)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSING.rawValue)
        #expect(sentControl(pair.engine.fireTimer())?.first != 0x25, "no close is sent afterwards")
        #expect(pair.engine.now == deadline)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue)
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
                let (type, flags) = withUnsafeBytes(of: effect.control) { ($0[0] & 0x0F, $0[1]) }
                #expect(type == 6, "only the turn goes back: there is no room for the message")
                #expect(view()?.state == terminal || flags & 1 == 1, "it says that a message waits")
                pair.done()
            }
        }
        // The first short turn asks for a full one; each one after that counts.
        #expect(turns == rounds + 2)
        let ended = try #require(view())
        #expect(ended.outcome == CYRINX_SESSION_OUTCOME_FAILED, "nothing was sent, so loss is certain")
        #expect(ended.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue && ended.rounds == 0)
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

    /// A pair whose endpoint 1 holds one received message, not claimed yet, and that message's transfer.
    private func linkWithMail(_ bytes: [UInt8], limit: UInt64 = 0) throws -> (MessageLink, UInt64) {
        let link = try MessageLink(seed: 72) { node, config in
            if node == 1 && limit != 0 { config.generation_limit = limit }
        }
        #expect(link.establish())
        link.send(0, bytes, reliable: true)
        func waiting() -> cyrinx_session_transfer_view_t? {
            link.nodes[1].transfers().first { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX != 0 }
        }
        link.run(until: link.air.now + 100_000, drain: false) { waiting() != nil }
        return (link, try #require(waiting()).id)
    }

    @Test("A message claimed unseen is still reported after a restart")
    func anUnseenClaimOutlivesARestart() throws {
        let bytes = messageBytes(300, seed: 2)
        let (link, waiting) = try linkWithMail(bytes)
        let engine = link.nodes[1]
        func reach(_ state: cyrinx_session_lifecycle_t) {
            link.run(until: link.air.now + 20_000, drain: false) {
                engine.snapshot().lifecycle == state.rawValue
            }
            #expect(engine.snapshot().lifecycle == state.rawValue)
        }
        link.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[0] }
        link.run(until: link.air.now + 100_000, drain: false) {
            engine.snapshot().connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue
        }
        // The application has seen everything up to here, then claims the message and restarts.
        let cursor = engine.subscribe().0.handle
        #expect(link.claim(1, waiting).1 == bytes)
        link.air.command(1, CYRINX_SESSION_INPUT_STOP) { _ in }
        reach(CYRINX_SESSION_LIFECYCLE_STOPPED)
        let started = link.air.command(1, CYRINX_SESSION_INPUT_START) { _ in }
        #expect(started.status == CYRINX_STATUS_OK)
        reach(CYRINX_SESSION_LIFECYCLE_RUNNING)
        let (rebased, view) = engine.rebase(cursor)
        #expect(rebased.status == CYRINX_STATUS_OK)
        let kept = withUnsafeBytes(of: view.transfers) { raw in
            Array(raw.bindMemory(to: cyrinx_session_transfer_view_t.self).prefix(Int(view.transfer_count)))
        }
        #expect(kept.map(\.id) == [waiting])
        #expect(kept.first?.outcome == CYRINX_SESSION_OUTCOME_RECEIVED)
        #expect(kept.first.map { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX } == 0)
    }

    @Test("A claim that would use the numbers kept for shutting down gives nothing and starts the shutdown")
    func aClaimAtTheGenerationReserveLeavesTheBufferAlone() throws {
        let bytes = messageBytes(300, seed: 2)
        // The same seed gives the same run, so the first one tells where the second must end.
        let reached = try linkWithMail(bytes).0.nodes[1].snapshot().generation
        let (link, waiting) = try linkWithMail(bytes, limit: reached + 3)
        #expect(link.nodes[1].snapshot().generation == reached)
        var buffer = [UInt8](repeating: 0xEE, count: bytes.count)
        let claim = buffer.withUnsafeMutableBytes { raw in
            link.air.command(1, CYRINX_SESSION_INPUT_CLAIM) {
                $0.handle = waiting
                $0.output = raw.baseAddress
                $0.value = UInt64(raw.count)
            }
        }
        #expect(claim.disposition == CYRINX_SESSION_DISPOSITION_EXHAUSTED.rawValue)
        #expect(claim.effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER).count == 1)
        #expect(buffer.allSatisfy { $0 == 0xEE }, "no byte of a message that was not handed over")
        let after = link.nodes[1].snapshot()
        #expect(after.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPING.rawValue)
        #expect(after.lifecycle_reason == CYRINX_SESSION_REASON_GENERATION_EXHAUSTED.rawValue)
    }
}

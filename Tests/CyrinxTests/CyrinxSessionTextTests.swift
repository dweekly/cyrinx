import CCyrinx
import Foundation
import Testing

/// A short text built independently of the engine's encoder: type 11,
/// association u24, message id u16, flags, length, the message, CRC over the
/// service id and the rest.
func makeText(
    tag: UInt32, id: UInt16, _ message: [UInt8], reliable: Bool = true, flags: UInt8? = nil,
    length: Int? = nil, service: UInt16 = 0
) -> [UInt8] {
    var bytes: [UInt8] = [0x2B, UInt8(tag >> 16), UInt8((tag >> 8) & 0xFF), UInt8(tag & 0xFF)]
    bytes += [UInt8(id >> 8), UInt8(id & 0xFF), flags ?? (reliable ? 1 : 0), UInt8(length ?? message.count)]
    bytes += message
    let crc = sessionCRC16([UInt8(service >> 8), UInt8(service & 0xFF)] + bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

func withTexts(_ config: inout cyrinx_session_config_t) {
    config.text_max_bytes = UInt32(CYRINX_SESSION_TEXT_MAX)
    config.text_airtime_ticks = 1500
}

private func textLink(seed: UInt64, faults: AirFaults = AirFaults()) throws -> MessageLink {
    try MessageLink(seed: seed, faults: faults) { _, config in withTexts(&config) }
}

/// The bound on a text's airtime is generous, so a turn taken for one would hold other messages too.
private func speakingLink(seed: UInt64) throws -> MessageLink {
    try flaggedLink(seed: seed, flags: CYRINX_SESSION_SPEAK_UP)
}

func flaggedLink(seed: UInt64, faults: AirFaults = AirFaults(), flags: UInt32) throws -> MessageLink {
    try MessageLink(seed: seed, faults: faults) { _, config in
        withTexts(&config)
        if flags & CYRINX_SESSION_SPEAK_UP != 0 { config.text_airtime_ticks = 4500 }
        config.association_flags |= flags
    }
}

private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

/// Short texts: a message whole in one control frame (C3-19).
@Suite struct CyrinxSessionTextTests {
    fileprivate func frames(_ link: MessageLink, type: UInt8, from sender: Int? = nil) -> [VirtualAir.Frame] {
        link.air.frames.filter { wireType($0.bytes) == type && (sender == nil || $0.sender == sender) }
    }

    @Test("A text each way with receipts, in one frame each, byte for byte as documented")
    func bothWays() throws {
        let link = try textLink(seed: 1)
        try #require(link.establish())
        let first = link.send(0, Array("hello".utf8), reliable: true)
        let second = link.send(1, Array("hi there".utf8), reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.claimed == [[Array("hi there".utf8)], [Array("hello".utf8)]])
        #expect(link.transfer(0, first.handle)?.outcome == confirmed)
        #expect(link.transfer(1, second.handle)?.outcome == confirmed)
        let tag = link.nodes[0].snapshot().connection.tag
        let hello = makeText(tag: tag, id: 0x8001, Array("hello".utf8))
        let answer = makeText(tag: tag, id: 0x0001, Array("hi there".utf8))
        #expect(frames(link, type: 11).map(\.bytes) == [hello, answer])
        #expect(frames(link, type: 7).isEmpty && link.air.bulkLog.isEmpty, "no announcement, no data frame")
    }

    @Test("The longest text is 238 bytes; one byte more goes as an announcement and a data frame")
    func theLongestText() throws {
        let link = try textLink(seed: 2)
        try #require(link.establish())
        var random = TestRandom(state: 5)
        let messages = [1, 130, 131, 238, 239].map { count in
            (0..<count).map { _ in UInt8(random.below(256)) }
        }
        for message in messages {
            link.send(0, message, reliable: true)
            link.run(until: link.air.now + 120_000) { link.settled }
        }
        #expect(link.claimed[1] == messages)
        #expect(frames(link, type: 11).map(\.bytes.count) == [11, 140, 141, 248])
        #expect(frames(link, type: 7).count == 1 && link.air.bulkLog.count == 1)
        // Without the bearer's text classes everything goes the long way.
        let plain = try MessageLink(seed: 2)
        try #require(plain.establish())
        plain.send(0, [1], reliable: true)
        plain.run(until: plain.air.now + 120_000) { plain.settled }
        #expect(plain.claimed[1] == [[1]] && frames(plain, type: 11).isEmpty)
    }

    @Test(
        "A lost text, and a lost receipt, are repaired by sending the same text again; it is delivered once")
    func lossesAreRepaired() throws {
        for lostType: UInt8 in [11, 8] {
            let link = try textLink(seed: 3)
            var lost = 0
            link.air.dropFrame = { _, bytes, _ in
                if wireType(bytes) == lostType && lost < 2 {
                    lost += 1
                    return true
                }
                return false
            }
            try #require(link.establish())
            let sent = link.send(0, [7, 8, 9], reliable: true)
            link.run(until: link.air.now + 120_000) { link.settled }
            #expect(link.claimed[1] == [[7, 8, 9]])
            #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
            let texts = frames(link, type: 11).map(\.bytes)
            #expect(texts.count == 3 && Set(texts).count == 1, "the same bytes each time")
        }
    }

    @Test("Never confirmed: failed only when nothing went out whole, otherwise unconfirmed")
    func withoutAReceipt() throws {
        let link = try textLink(seed: 4)
        link.air.dropFrame = { _, bytes, _ in wireType(bytes) == 8 }
        try #require(link.establish())
        let sent = link.send(0, [1], reliable: true)
        link.run(until: link.air.now + 600_000) { link.settled }
        #expect(link.claimed[1] == [[1]])
        #expect(link.transfer(0, sent.handle)?.outcome == CYRINX_SESSION_OUTCOME_UNCONFIRMED)
    }

    @Test("After a text the turn is lent for a receipt, one text and the return; a long reply asks for more")
    func shortLeases() throws {
        let link = try textLink(seed: 5)
        try #require(link.establish())
        let before = link.air.frames.count
        link.send(0, [1], reliable: true)
        link.send(1, [2], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        let grants = link.air.frames[before...].filter { wireType($0.bytes) == 4 }
        // 13 units for a return, 3200 ticks for a receipt and 1500 for a text.
        let lease: UInt8 = 32  // (13 * 256 + 3200 + 1500) / 256, rounded up
        #expect(!grants.isEmpty && grants.allSatisfy { $0.bytes[1] == lease })
        let reply = link.send(1, [UInt8](repeating: 3, count: 2000), reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(1, reply.handle)?.outcome == confirmed && link.claimed[0].last?.count == 2000)
        #expect(link.air.frames.contains { wireType($0.bytes) == 4 && $0.bytes[1] == 96 })
    }

    @Test(
        "A responder whose receipt does not fit the short turn gets a full one, and both texts are confirmed")
    func aShortTurnTooShort() throws {
        // The two bound their own control airtime differently, so the initiator's short lease (6,912 ticks,
        // of which the responder keeps 4,000 for its return) has no room for a receipt of up to 4,000.
        let link = try MessageLink(seed: 8) { node, config in
            withTexts(&config)
            config.control_airtime_ticks = node == 0 ? 1200 : 4000
            config.max_rounds = node == 0 ? 16 : 1
        }
        try #require(link.establish())
        let first = link.send(0, [1], reliable: true)
        let second = link.send(1, [2], reliable: true)
        link.run(until: link.air.now + 120_000) { link.settled }
        #expect(link.transfer(0, first.handle)?.outcome == confirmed)
        #expect(link.transfer(1, second.handle)?.outcome == confirmed)
    }

    @Test("When every return is lost, a long message still gets a turn that holds it")
    func lostReturnsDoNotStarveALongMessage() throws {
        let link = try textLink(seed: 9)
        link.air.dropFrame = { _, bytes, _ in wireType(bytes) == 6 }
        try #require(link.establish())
        let long = link.send(1, [UInt8](repeating: 7, count: 239), reliable: true)
        for index: UInt8 in 0..<3 { link.send(0, [index], reliable: true) }
        link.run(until: link.air.now + 120_000) { link.transfer(1, long.handle)?.outcome == confirmed }
        #expect(link.transfer(1, long.handle)?.outcome == confirmed)
    }

    @Test("A malformed text is refused, and one under another association or from our own side is not taken")
    func malformedTexts() throws {
        let link = try textLink(seed: 6)
        try #require(link.establish())
        let (tag, _) = link.peerAddress(of: 1)
        let before = link.nodes[1].snapshot()
        var malformed = [makeText(tag: tag, id: 0x8001, []), makeText(tag: 0, id: 0x8001, [1])]
        malformed.append(makeText(tag: tag, id: 0x8001, [1, 2], length: 1))
        malformed.append(makeText(tag: tag, id: 0x8001, [1, 2], length: 3))
        malformed.append(makeText(tag: tag, id: 0x8001, [1], flags: 2))
        malformed.append(makeText(tag: tag, id: 0x8001, [1], service: 9))
        malformed.append(makeText(tag: tag, id: 0x8000, [1]))
        for bytes in malformed { link.inject(1, control: bytes) }
        #expect(
            link.nodes[1].snapshot().control_rejected == before.control_rejected + UInt64(malformed.count))
        link.inject(1, control: makeText(tag: tag ^ 1, id: 0x8001, [1]))
        link.inject(1, control: makeText(tag: tag, id: 0x0001, [1]))
        #expect(link.nodes[1].snapshot().messages_rejected == before.messages_rejected + 2)
        link.drainMailboxes()
        #expect(link.claimed[1].isEmpty)
        // A copy of an accepted text is not delivered again; other bytes under its id change nothing.
        link.inject(1, control: makeText(tag: tag, id: 0x8001, [5]))
        link.inject(1, control: makeText(tag: tag, id: 0x8001, [5]))
        link.inject(1, control: makeText(tag: tag, id: 0x8001, [6]))
        link.drainMailboxes()
        #expect(link.claimed[1] == [[5]])
    }

    @Test("A text confirms the connection: it may be the first thing the responder hears after accepting")
    func aTextConfirmsTheConnection() throws {
        let link = try textLink(seed: 7)
        link.air.dropFrame = { _, bytes, _ in wireType(bytes) == 4 }  // no grant ever arrives
        link.air.start(0, at: 0)
        link.air.start(1, at: 100)
        var sent = false
        link.run(until: 60_000) {
            let views = link.nodes.map { $0.snapshot().connection }
            if views[0].id == 0, let peer = link.nodes[0].peers().first {
                link.air.command(0, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
            }
            if !sent, views[0].state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue {
                link.connection = views.map(\.id)
                link.send(0, [42], reliable: true)
                sent = true
            }
            return !link.claimed[1].isEmpty
        }
        #expect(link.claimed[1] == [[42]])
        #expect(link.nodes[1].snapshot().connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
    }

    @Test(
        "Through loss, copies, delay and damage: nothing false, nothing twice, no two at once",
        arguments: [false, true], [false, true])
    func sweep(speaking: Bool, bundled: Bool) throws {
        let flags = (speaking ? CYRINX_SESSION_SPEAK_UP : 0) | (bundled ? CYRINX_SESSION_BUNDLE : 0)
        var (delivered, endedEarly) = (0, 0)
        for seed: UInt64 in 1...150 {
            let faults = AirFaults(
                lossPerMille: 150, duplicatePerMille: 200, corruptPerMille: 50, maxDelay: 1500)
            let link = try flaggedLink(seed: seed, faults: faults, flags: flags)
            guard link.establish() else { continue }
            var random = TestRandom(state: seed)
            for index in 0..<6 {
                let long = random.below(4) == 0
                let count = 1 + Int(random.below(long ? 3000 : 238))
                let bytes = [UInt8(index)] + (0..<count).map { _ in UInt8(random.below(256)) }
                link.send(Int(random.below(2)), bytes, reliable: random.below(5) != 0)
            }
            link.run(until: link.air.now + 900_000) { link.settled }
            #expect(link.settled, "seed \(seed)")
            for node in 0..<2 {
                #expect(link.falseDeliveries(to: node).isEmpty, "seed \(seed)")
                #expect(link.falseReceipts(from: node).isEmpty, "seed \(seed)")
                for message in link.sent[node]
                where link.transfer(node, message.id)?.outcome == CYRINX_SESSION_OUTCOME_FAILED {
                    #expect(
                        !link.claimed[1 - node].contains(message.bytes), "seed \(seed): failed yet delivered")
                }
                delivered += link.claimed[node].count
            }
            // Silence for the whole link timeout ends the connection on one side first; then it greets again.
            let ended =
                link.air.connectionLog.first {
                    $0.tick > link.establishedAt && $0.state != CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
                }?.tick ?? .max
            endedEarly += ended == .max ? 0 : 1
            #expect(unlentAcknowledgements(link) == 0, "seed \(seed)")
            // Speaking up trades that rule for a quicker answer.
            #expect(
                speaking || link.air.overlappingFrames(from: link.establishedAt, until: ended).isEmpty,
                "seed \(seed)")
        }

        // A bundle that is lost leaves nothing else of its turn to hear, so silence is likelier.
        let limit = bundled ? 25 : 10
        #expect(delivered > 700 && endedEarly < limit, "\(delivered) delivered, \(endedEarly) ended early")
    }
}

/// CYRINX_SESSION_SPEAK_UP (docs/SESSION_ENGINE.md, "Speaking up").
extension CyrinxSessionTextTests {
    private struct Quiet {
        let id: UInt64
        let node: Int
        let at: UInt64
    }

    /// Connects, lets both sides go quiet, and gives the responder one message.
    private func quietThenSend(_ link: MessageLink, _ message: [UInt8]) throws -> Quiet {
        let (node, at) = try quiet(link)
        return Quiet(id: link.send(node, message, reliable: true).handle, node: node, at: at)
    }

    /// The responder of a connection on which nothing has been said for a while, and the time.
    private func quiet(_ link: MessageLink) throws -> (node: Int, at: UInt64) {
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_RESPONDER)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        // Just after a return: the next idle grant is most of a poll away.
        let before = frames(link, type: 6).count
        link.run(until: link.air.now + 60_000) { frames(link, type: 6).count > before + 1 }
        link.run(until: link.air.now + 6_000) { false }
        return (node, link.air.now)
    }

    /// Acknowledgements a responder sent although no turn had been lent since its last return: the
    /// initiator would take one for the answer to a turn it handed over (composed_after_data).
    fileprivate func unlentAcknowledgements(_ link: MessageLink) -> Int {
        var (lent, count): (UInt8?, Int) = (nil, 0)  // the number of the turn lent last, until it is returned
        let grantee = grantee(link)
        for frame in link.air.frames {
            for part in bundleParts(frame.bytes) {
                switch wireType(part) {
                case 4: lent = part[13]
                case 6 where part[13] == lent: lent = nil  // not a request, which repeats an older one
                case 8 where lent == nil && grantee == frame.sender: count += 1
                default: break
                }
            }
        }
        return count
    }

    /// The node that never grants.
    private func grantee(_ link: MessageLink) -> Int? {
        link.air.frames.first { bundleParts($0.bytes).contains { wireType($0) == 4 } }.map { 1 - $0.sender }
    }

    @Test("A text on its last round is not spent on speaking up: it asks for a turn and goes in that")
    func keepsARound() throws {
        let link = try MessageLink(seed: 15) { _, config in
            withTexts(&config)
            config.association_flags |= CYRINX_SESSION_SPEAK_UP
            config.max_rounds = 1
        }
        let sent = try quietThenSend(link, [5])
        link.run(until: link.air.now + 200_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        let after = link.air.frames.filter { $0.start >= sent.at }.map { wireType($0.bytes) }
        #expect(after.prefix(3) == [6, 4, 11])
    }

    @Test("Once quiet, a responder that may speak up sends its text without waiting for a turn")
    func speaksUp() throws {
        let link = try speakingLink(seed: 12)
        let sent = try quietThenSend(link, [1, 2, 3])
        link.run(until: link.air.now + 100) { false }
        #expect(link.transfer(sent.node, sent.id)?.state == CYRINX_SESSION_TRANSFER_RENDERING.rawValue)
        #expect(link.transfer(sent.node, sent.id)?.message_id != 0)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [[1, 2, 3]])
        let after = link.air.frames.filter { $0.start >= sent.at }
        #expect(after.first.map { wireType($0.bytes) } == 11 && after.first?.start == sent.at)
        // Without the setting the first thing on the air is the grant it waited for.
        let waiting = try textLink(seed: 12)
        let late = try quietThenSend(waiting, [1, 2, 3])
        waiting.run(until: waiting.air.now + 60_000) { waiting.settled }
        #expect(waiting.air.frames.first { $0.start >= late.at }.map { wireType($0.bytes) } == 4)
    }

    @Test("Once quiet, a responder that may speak up says at once that it ends the connection")
    func closesUnasked() throws {
        for speaks in [true, false] {
            let link = speaks ? try speakingLink(seed: 16) : try textLink(seed: 16)
            let quiet = try quiet(link)
            link.air.command(quiet.node, CYRINX_SESSION_INPUT_DISCONNECT) {
                $0.handle = link.connection[quiet.node]
            }
            link.run(until: link.air.now + 6_000) { false }
            let first = link.air.frames.first { $0.start >= quiet.at }
            let other = link.nodes[1 - quiet.node].snapshot().connection
            #expect((first?.start == quiet.at) == speaks)
            if speaks {
                #expect(other.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
                let own = link.nodes[quiet.node].snapshot().connection
                #expect(own.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
            }
        }
    }

    @Test("A reply sent just after a long message was received does not wait out its airtime again")
    func repliesAfterALongMessage() throws {
        let link = try speakingLink(seed: 15)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_RESPONDER)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        link.run(until: link.air.now + 60_000) { !frames(link, type: 6).isEmpty }
        link.send(1 - node, [UInt8](repeating: 7, count: 2000), reliable: true)
        link.run(until: link.air.now + 60_000) { link.air.frames.contains { $0.bytes.count > 1_000 } }
        // The bearer reports the message's frame with its own length, long as that is over by then.
        let epoch = link.nodes[node].snapshot().epoch
        link.air.command(node, CYRINX_SESSION_INPUT_CONTROL_RECEIVED) {
            $0.epoch = epoch
            $0.arg0 = 20_000
        }
        link.run(until: link.air.now + 60_000) { link.settled }
        link.run(until: link.air.now + 1_000) { false }
        let at = link.air.now
        link.send(node, [1, 2, 3], reliable: true)
        link.run(until: at + 60_000) { link.settled }
        #expect(link.settled)
        #expect(link.air.frames.first { $0.start >= at }.map { wireType($0.bytes) } == 11)
        #expect(link.air.frames.first { $0.start >= at }.map { $0.start - at } ?? 99_999 < 2_000)
    }

    @Test("A longer message goes at once too: announcement, all its frames, receipt", arguments: [2000, 9000])
    func sendsAWholeMessageAtOnce(length: Int) throws {
        let link = try speakingLink(seed: 16)
        let message = [UInt8](repeating: 9, count: length)
        let sent = try quietThenSend(link, message)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [message])
        let after = link.air.frames.filter { $0.start >= sent.at }
        let own = after.prefix { $0.sender == sent.node }
        #expect(own.first?.start == sent.at && own.first.map { wireType($0.bytes) } == 7)
        #expect(own.dropFirst().allSatisfy { $0.bulk != nil } && own.count == (length == 2000 ? 2 : 5))
        // The receipt answers neither the announcement alone nor a frame that is not the last.
        #expect(after.dropFirst(own.count).first?.start ?? 0 >= own.last?.end ?? .max)
        #expect(!after.dropFirst(own.count).contains { $0.bulk != nil })
    }

    @Test("A lost frame among several is listed as soon as the last one was read")
    func aLostFrameAmongSeveral() throws {
        let link = try speakingLink(seed: 19)
        let message = [UInt8](repeating: 9, count: 9000)
        let sent = try quietThenSend(link, message)
        var count = 0
        link.air.dropFrame = { sender, _, _ in
            count += sender == sent.node ? 1 : 0
            return sender == sent.node && count == 3
        }
        link.run(until: link.air.now + 120_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [message])
        let after = link.air.frames.filter { $0.start >= sent.at }
        let own = after.prefix { $0.sender == sent.node }
        let list = after.dropFirst(own.count).first
        #expect(own.count == 5 && list.map { wireType($0.bytes) } == 8)
        #expect((list?.start ?? .max) - (own.last?.end ?? 0) <= 2_500)
    }

    @Test("When that is lost the message is not sent that way again: it needs a turn")
    func aLostMessageNeedsATurn() throws {
        let link = try speakingLink(seed: 17)
        let message = [UInt8](repeating: 9, count: 2000)
        let sent = try quietThenSend(link, message)
        var toLose = 2
        link.air.dropFrame = { sender, _, _ in
            guard sender == sent.node, toLose > 0 else { return false }
            toLose -= 1
            return true
        }
        link.run(until: link.air.now + 120_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [message])
        let after = link.air.frames.filter { $0.start >= sent.at }
        let lost = after.prefix { $0.sender == sent.node }
        #expect(lost.map { $0.bulk != nil } == [false, true])
        // Its data goes out again only in a turn it was lent.
        let next = after.dropFirst(2).prefix { $0.bulk == nil }
        #expect(next.contains { $0.sender != sent.node && wireType($0.bytes) == 4 })
    }

    @Test("For a message that does not fit in one turn it repeats its return with the pending flag, and is granted a full turn")
    func asksForATurn() throws {
        let link = try speakingLink(seed: 13)
        let message = [UInt8](repeating: 9, count: 12_000)
        let sent = try quietThenSend(link, message)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [message])
        let after = link.air.frames.filter { $0.start >= sent.at }
        #expect(after.prefix(2).map { wireType($0.bytes) } == [6, 4])
        #expect(after.first?.start == sent.at && after.dropFirst().first?.bytes[1] == 96)
    }

    @Test("A lost grant costs one answer time, not the lease it lent", arguments: [true, false])
    func aLostGrantIsNoticed(speaking: Bool) throws {
        let link = speaking ? try speakingLink(seed: 18) : try textLink(seed: 18)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_INITIATOR)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        link.run(until: link.air.now + 60_000) { !frames(link, type: 6).isEmpty }
        var lost = false
        link.air.dropFrame = { sender, bytes, _ in
            defer { lost = lost || (sender == node && wireType(bytes) == 4) }
            return !lost && sender == node && wireType(bytes) == 4
        }
        // A bulk message, so that the grant behind it lends the full lease.
        let id = link.send(node, [UInt8](repeating: 3, count: 2000), reliable: true).handle
        link.run(until: link.air.now + 60_000) { lost }
        let at = link.air.now
        link.run(until: at + 120_000) { link.settled }
        #expect(link.transfer(node, id)?.outcome == confirmed)
        #expect(speaking ? link.air.now - at < 15_000 : link.air.now - at > 20_000)
        #expect(link.claimed[1 - node].count == 1)
    }

    /// The peer may be using the turn after all, so the next must not end sooner.
    @Test func aTurnLentAgainIsNoShorter() throws {
        let link = try speakingLink(seed: 19)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_INITIATOR)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        link.run(until: link.air.now + 60_000) { !frames(link, type: 6).isEmpty }
        // Best effort: once it is sent nothing is left that would ask for a long turn.
        let at = link.air.now
        _ = link.send(node, [UInt8](repeating: 3, count: 2000), reliable: false)
        var leases: [UInt8] = []
        link.air.dropFrame = { sender, bytes, _ in
            guard sender == node, wireType(bytes) == 4 else { return false }
            leases.append(bytes[1])
            return leases.count == 1
        }
        defer { link.air.dropFrame = { _, _, _ in false } }
        link.run(until: at + 60_000) { leases.count > 1 }
        #expect(leases.count > 1 && leases[0] == leases[1], "\(leases)")
    }

    @Test("Unheard, it speaks up twice and then waits for a grant, which still delivers the message once")
    func speaksUpTwice() throws {
        let link = try speakingLink(seed: 14)
        var lost = 0
        link.air.dropFrame = { _, bytes, _ in
            guard wireType(bytes) == 11, lost < 2 else { return false }
            lost += 1
            return true
        }
        let sent = try quietThenSend(link, [5])
        link.run(until: link.air.now + 120_000) { link.settled }
        #expect(link.transfer(sent.node, sent.id)?.outcome == confirmed)
        #expect(link.claimed[1 - sent.node] == [[5]])
        let after = link.air.frames.filter { $0.start >= sent.at }.map { wireType($0.bytes) }
        let grant = try #require(after.firstIndex(of: 4))
        let spokenUp = after[..<grant].filter { $0 == 11 }.count
        #expect((1...2).contains(spokenUp) && after[grant...].contains(11), "\(after.prefix(8))")
    }

    @Test("A receipt it owes neither goes out with the text nor holds the text back")
    func speaksUpOwingAReceipt() throws {
        let link = try speakingLink(seed: 16)
        let air = link.air
        let node = try quietThenSend(link, [1]).node
        link.run(until: air.now + 60_000) { link.settled }
        // The peer's text is slow to decode: it arrives while the return to the turn after it plays.
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            guard frame.sender != node, wireType(frame.bytes) == 11 else { return nil }
            return (frame.end + 1_700, false)
        }
        defer { air.deliveryOverride = { _, _ in nil } }
        let returns = frames(link, type: 6).count
        link.send(1 - node, [2], reliable: true)
        var owing = false
        link.run(until: air.now + 60_000) {
            guard frames(link, type: 6).count > returns, let back = frames(link, type: 6).last,
                back.start < air.now, air.now < back.end
            else { return false }
            owing = link.nodes[node].transfers().contains { $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED }
            return owing
        }
        // Nor does it hear the peer again until it has spoken.
        let at = air.now
        air.dropFrame = { [unowned air] from, _, _ in  // or the air would keep itself alive
            from != node && !air.frames.contains { $0.sender == node && $0.start >= at }
        }
        let sent = link.send(node, [3], reliable: true).handle
        link.run(until: at + 60_000) { link.settled }
        let after = air.frames.filter { $0.sender == node && $0.start >= at }.map { wireType($0.bytes) }
        #expect(owing && link.transfer(node, sent)?.outcome == confirmed)
        #expect(after.first == 11 && link.claimed[1 - node] == [[1], [3]] && link.claimed[node] == [[2]])
    }

    /// How long after a lost grant the initiator takes the turn back, with sound of 3 s heard at `sounds`.
    private func reclaimDelay(sounds: [UInt64], speaking: Bool = true) throws -> UInt64 {
        let link = try MessageLink(seed: 19) { _, config in
            withTexts(&config)
            config.text_airtime_ticks = 4500
            if speaking { config.association_flags |= CYRINX_SESSION_SPEAK_UP }
        }
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_INITIATOR)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        var lost = false
        link.air.dropFrame = { sender, bytes, _ in
            lost = lost || (sender == node && wireType(bytes) == 4)
            return true
        }
        link.send(node, [UInt8](repeating: 3, count: 2000), reliable: true)
        link.run(until: link.air.now + 60_000) { lost }
        try #require(lost)
        let (at, before) = (link.air.now, link.nodes[node].snapshot().turns_reclaimed)
        let taken = { link.nodes[node].snapshot().turns_reclaimed > before }
        for sound in sounds {
            link.run(until: at + sound) { taken() }
            if taken() { break }
            let epoch = link.nodes[node].snapshot().epoch
            link.air.command(node, CYRINX_SESSION_INPUT_CONTROL_RECEIVED) {
                $0.epoch = epoch
                $0.arg0 = 3_000
            }
        }
        link.run(until: at + 60_000) { taken() }
        try #require(taken())
        return link.air.now - at
    }

    @Test("Sound puts off taking a lent turn back, never past the lease")
    func soundPutsTheReclaimOff() throws {
        let silent = try reclaimDelay(sounds: [])
        let once = try reclaimDelay(sounds: [2_000])
        let always = try reclaimDelay(sounds: (1...30).map { $0 * 2_000 })
        let lease = try reclaimDelay(sounds: [], speaking: false)
        #expect(once > silent && once < lease)
        #expect(always > once && always <= lease + 250)  // it looks every 250 ticks
    }

    @Test("Sound that does not decode, heard while it speaks up, puts the second try off")
    func hearsSoundWhileSpeakingUp() throws {
        let link = try speakingLink(seed: 14)
        let sent = try quietThenSend(link, [5])
        link.air.dropFrame = { _, _, _ in true }  // so no grant gives it a turn
        link.run(until: sent.at + 100) { false }
        let first = try #require(link.air.frames.last)
        let airtime: UInt64 = 8_000
        let epoch = link.nodes[sent.node].snapshot().epoch
        link.air.command(sent.node, CYRINX_SESSION_INPUT_CONTROL_RECEIVED) {
            $0.epoch = epoch
            $0.arg0 = UInt32(airtime)
        }
        let until = link.air.now + airtime
        link.run(until: until + 30_000) { self.frames(link, type: 11).count > 1 }
        let second = try #require(frames(link, type: 11).last)
        #expect(wireType(first.bytes) == 11 && second.start > until)
    }
}

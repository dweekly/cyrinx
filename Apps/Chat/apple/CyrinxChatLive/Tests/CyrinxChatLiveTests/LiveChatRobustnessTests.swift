import CyrinxChatKit
import CyrinxChatLive
import Foundation
import Testing

/// Reconnection scopes, full link queues and lost link events.
@Suite("LiveChatTransportClient under reconnection and full link queues")
struct LiveChatRobustnessTests {
    @Test("a new link connection starts a new sequence scope at both ends")
    func sequenceScopePerConnection() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.mailbox += [
            (1, Script.envelope(sequence: 1, body: "a1", id: 1)),
            (2, Script.envelope(sequence: 2, body: "a2", id: 2)),
        ]
        client.pumpOnce()
        _ = try await client.send(body: "first")
        port.events += [
            Script.connection(LinkConstants.connectionFailed, reason: 1),
            Script.connection(LinkConstants.connectionEstablishing, id: 2),
            Script.connection(LinkConstants.connectionActive, id: 2),
        ]
        client.pumpOnce()
        port.events.append(Script.connection(LinkConstants.connectionActive, id: 2))  // repeated: no reset
        port.mailbox.append((3, Script.envelope(sequence: 1, body: "b1", id: 3)))
        client.pumpOnce()
        _ = try await client.send(body: "second")
        let sequences = try port.sent.map { try ChatEnvelopeCodec.decode(Data($0.payload)).sequence }
        #expect(sequences == [1, 1])
        #expect(port.sentOn == [1, 2])
        await client.stop()
        let received = await allEvents(client).compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { return message.body }
            return nil
        }
        #expect(received == ["a1", "a2", "b1"])
    }

    @Test("a stop refused by a full command queue is asked again")
    func stopRetried() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.refuseCommands = 2
        await client.disconnect()
        #expect(port.stopCount == 1)
        #expect(port.shutDownCount == 1)
        await client.stop()
    }

    @Test("the other device is told before the link stops, if there is one and for a while only")
    func goodbye() async throws {
        let port = ScriptedLinkPort()
        let ending = try await connected(port, goodbyeTimeout: .seconds(30))  // it answers; a busy computer is slow
        port.events.append(Script.rejected(command: 77, reason: 16))  // of an older cancel: changes nothing
        await ending.stop()
        #expect(!port.stoppedTooSoon)
        #expect(port.disconnectCount == 1 && port.stopCount == 1 && port.shutDownCount == 1)

        let silent = ScriptedLinkPort()
        silent.answersDisconnect = false
        try await connected(silent).stop()
        #expect(silent.disconnectCount == 1 && silent.stopCount == 1 && silent.shutDownCount == 1)

        let alone = ScriptedLinkPort()
        let client = try await connected(alone)
        alone.events.append(Script.connection(LinkConstants.connectionFailed, reason: 1))
        client.pumpOnce()
        await client.stop()
        #expect(alone.disconnectCount == 0 && alone.stopCount == 1 && alone.shutDownCount == 1)
    }

    @Test("sound that stopped for good ends the session at once, with the reason and without a goodbye")
    func audioStopped() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "on its way")
        port.problem = "A call took over the sound."
        let started = ContinuousClock.now
        client.pumpOnce()
        await client.stop()
        // No waiting for a link whose clock stands still.
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(port.shutDownCount == 1)
        let events = await allEvents(client)
        #expect(events.contains(.clientFailed(reason: "A call took over the sound.")))
        #expect(
            events.contains(.messageStatusChanged(messageIdHex: id, status: .failed(reason: "audioStopped"))))
        #expect(events.last == .connectionChanged(.disconnected(reason: "audioStopped")))
        #expect(client.diagnostics().audioProblem == "A call took over the sound.")
    }

    @Test("sound that stops during the goodbye ends the wait")
    func audioStoppedWhileEnding() async throws {
        let port = ScriptedLinkPort()
        port.answersDisconnect = false
        let client = try await connected(port, goodbyeTimeout: .seconds(60))
        port.problem = "A call took over the sound."
        let started = ContinuousClock.now
        await client.stop()
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(port.shutDownCount == 1)
        let events = await allEvents(client)
        #expect(events.last == .connectionChanged(.disconnected(reason: "stopped")))
    }

    @Test("sound has stalled when the count stands still, not when the app had been asleep")
    func stall() {
        var watch = AudioStallWatch(patience: .seconds(2), polls: 50)
        let start = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
        for n in 0..<1_000 where watch.hasStalled(captured: UInt64(n / 2), at: at(10 * n)) {
            Issue.record("stalled while the count grew")
        }
        let onWaking = watch.hasStalled(captured: 499, at: at(60_000))  // asleep for 50 s, then asked once
        let afterwards = watch.hasStalled(captured: 500, at: at(60_010))  // and the sound goes on
        #expect(!onWaking && !afterwards)
        let first = (0..<400).first { watch.hasStalled(captured: 500, at: at(60_020 + 10 * $0)) }
        #expect(first.map { 1_990...2_010 ~= 10 + 10 * $0 } == true)
    }

    @Test("a passing moment is not steady")
    func steady() {
        var watch = SteadyWatch(patience: .milliseconds(500), polls: 10)
        let start = ContinuousClock.now
        func isSteady(_ condition: Bool, _ ms: Int) -> Bool {
            watch.isSteady(condition, at: start + .milliseconds(ms))
        }
        for ms in stride(from: 0, to: 2_000, by: 10) where isSteady(ms % 400 != 0, ms) {
            Issue.record("steady at \(ms) ms, though it was interrupted every 400 ms")
        }
        let first = stride(from: 2_010, to: 4_000, by: 10).first { isSteady(true, $0) }
        #expect(first == 2_110)  // it last failed at 1,600 ms and has held since 1,610
    }

    @Test("after lost events, a message that arrived before its connection ended is still shown")
    func leftover() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.mailbox.append((1, Script.envelope(sequence: 1, body: "old")))
        var lost = LinkPortEvent(kind: LinkConstants.eventEventsLost)
        lost.value = 1
        port.events += [lost, Script.connection(LinkConstants.connectionClosed, reason: 22)]
        client.pumpOnce()
        await client.stop()
        #expect(await allEvents(client).contains { if case .messageReceived = $0 { true } else { false } })
    }

    @Test("a cancel refused by a full command queue is retried after service")
    func cancelRetried() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "cancel me")
        let command = try #require(port.sent.first).command
        port.events.append(
            Script.outbound(command: command, transfer: 9, state: LinkConstants.transferAccepted))
        client.pumpOnce()
        port.refuseCommands = 1
        await client.cancelSend(messageIdHex: id)
        #expect(port.cancels.isEmpty)
        client.pumpOnce()
        #expect(port.cancels == [9])
        client.pumpOnce()
        #expect(port.cancels == [9])
        await client.stop()
    }

    @Test(
        "lost link events fail every open message and end the session, after handing over what arrived",
        .timeLimit(.minutes(1)))
    func eventsLostFailOpenSends() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "x")
        var lost = LinkPortEvent(kind: LinkConstants.eventEventsLost)
        lost.value = 3
        port.events.append(lost)
        port.mailbox.append((1, Script.envelope(sequence: 1, content: .text("arrived"))))
        port.refuseCommands = 1
        client.pumpOnce()
        #expect(client.diagnostics().linkEventsLost == 3)
        // The connection it knows may be gone, so it takes no more messages for it.
        await #expect(throws: ChatSimulatedTransportError.terminal) { try await client.send(body: "y") }
        // It stops by itself, also when the link was too busy to take the stop at first.
        let events = await allEvents(client)
        #expect(port.stopCount == 1)  // accepted the second time
        #expect(port.shutDownCount == 1)
        let failed = ChatMessageDisplayStatus.failed(reason: "linkEventsLost")
        #expect(events.contains(.messageStatusChanged(messageIdHex: id, status: failed)))
        #expect(
            events.contains(.clientFailed(reason: "The app fell behind and lost track of the connection.")))
        #expect(events.last == .connectionChanged(.disconnected(reason: "linkEventsLost")))
        let received = events.compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { return message.body }
            return nil
        }
        #expect(received == ["arrived"])
    }

    @Test("a received message with the id of one of our own is dropped")
    func idCollision() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        _ = try await client.send(body: "mine")
        let ours = try ChatEnvelopeCodec.decode(Data(try #require(port.sent.first).payload)).messageId
        port.mailbox.append((1, Script.envelope(sequence: 1, content: .text("x"), id: ours)))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["idCollision": 1])
        await client.stop()
    }

    @Test("the id of a shown message is never accepted again, however many follow")
    func shownIdsAreNotForgotten() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        func id(_ n: UInt64) -> Data { withUnsafeBytes(of: n.bigEndian) { Data(repeating: 0, count: 8) + Data($0) } }
        // More than the 4,096 ids that were once remembered.
        for n in 1...UInt64(4_200) {
            port.mailbox.append((n, Script.envelope(sequence: n, content: .text("x"), id: id(n))))
            client.pumpOnce()
        }
        port.mailbox.append((5_000, Script.envelope(sequence: 4_201, content: .text("again"), id: id(1))))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["duplicate": 1])
        await client.stop()
    }
}

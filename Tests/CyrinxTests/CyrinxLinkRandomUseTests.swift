import CCyrinx
import Foundation
import Testing

/// Two links used at random over the simulated channel: sends of any size and kind, cancels,
/// disconnects, stops and starts, a worker or a speaker that stalls, stretches of lost sound.
/// Whatever happens, each end's reports must be true and complete.
@Suite("Live link: random use")
struct CyrinxLinkRandomUseTests {
    /// What one end was asked to do, beside the events it reported.
    private final class User {
        let end: LinkEndpoint
        var sent: [UInt64: [UInt8]] = [:]
        var commands: [UInt64] = []
        var claimed: [UInt64: [UInt8]] = [:]
        var resumeAt = 0
        var speakerAt = 0
        var running = true
        var disconnected = false  // since the last start: a link then waits to be asked
        private var seen = 0

        init(_ end: LinkEndpoint) { self.end = end }

        func claimNew() {
            while seen < end.events.count {
                let event = end.events[seen]
                seen += 1
                if event.kind == CYRINX_LINK_EVENT_TRANSFER, event.outcome == CYRINX_LINK_OUTCOME_RECEIVED,
                    event.state == CYRINX_LINK_TRANSFER_TERMINAL, let bytes = end.claim(event.transfer)
                {
                    claimed[event.transfer] = bytes
                }
            }
        }
    }

    private static func send(_ user: User, _ rng: inout SRX.Rng, serial: Int) {
        guard user.running else { return }
        let size = [5, 30, 200, 900, 2_500, 9_000][rng.below(6)]
        var bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ serial) }
        for (index, byte) in "\(user.end.name)\(1_000 + serial)".utf8.enumerated() {
            bytes[index] = byte
        }
        let flags = rng.below(3) == 0 ? UInt32(CYRINX_LINK_SEND_BEST_EFFORT) : 0
        var command: UInt64 = 0
        guard cyrinx_link_send(user.end.link, bytes, bytes.count, flags, &command) == CYRINX_STATUS_OK else {
            return  // refused at once: the command queue is full while the worker is stalled
        }
        user.sent[command] = bytes
    }

    private static func act(_ user: User, _ rng: inout SRX.Rng, position: Int, serial: Int) {
        let end = user.end
        switch rng.below(20) {
        case 0..<8:
            send(user, &rng, serial: serial)
        case 8..<11:
            let out = end.transfers(direction: CYRINX_LINK_DIRECTION_OUTBOUND)
            if let transfer = out.last?.transfer { user.commands.append(end.cancel(transfer)) }
        case 11:
            _ = end.disconnectCommand()
            user.disconnected = true
        case 12:
            if (user.running ? end.stop() : end.start()) != 0 {
                user.running.toggle()
                user.disconnected = false
            }
        case 13..<16:
            end.stalled = true
            user.resumeAt = position + rng.below(48_000 * 12)
        case 16..<18:
            end.speakerStalled = true
            user.speakerAt = position + rng.below(48_000 * 3)
        default: break
        }
    }

    private static func check(_ user: User, _ other: User, _ label: String) {
        let end = user.end
        let transfers = end.events.filter { $0.kind == CYRINX_LINK_EVENT_TRANSFER }
        for (transfer, reports) in Dictionary(grouping: transfers, by: \.transfer) {
            let ends = reports.filter { $0.state == CYRINX_LINK_TRANSFER_TERMINAL }
            #expect(ends.count == 1, "\(label): transfer \(transfer) ended \(ends.count) times")
            #expect(reports.last?.state == CYRINX_LINK_TRANSFER_TERMINAL, "\(label): report after the end")
            #expect(Set(reports.map(\.connection)).count == 1, "\(label): transfer \(transfer) moved")
            #expect(reports.allSatisfy { $0.sample_end >= $0.sample_first || $0.sample_end == 0 }, "\(label)")
        }
        for (command, bytes) in user.sent {
            let answers = end.events.filter {
                $0.command == command
                    && ($0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED
                        || $0.state == CYRINX_LINK_TRANSFER_ACCEPTED)
            }
            #expect(answers.count == 1, "\(label): send \(command) answered \(answers.count) times")
            let copies = other.claimed.values.filter { $0 == bytes }.count
            #expect(copies <= 1, "\(label): send \(command) delivered \(copies) times")
            guard
                let last = transfers.last(where: {
                    $0.command == command && $0.state == CYRINX_LINK_TRANSFER_TERMINAL
                })
            else { continue }
            if last.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED {
                #expect(copies == 1, "\(label): send \(command) confirmed, not delivered")
            }
            if last.outcome == CYRINX_LINK_OUTCOME_FAILED || last.outcome == CYRINX_LINK_OUTCOME_PARTIAL {
                #expect(copies == 0, "\(label): send \(command) \(last.outcome)/\(last.reason), delivered")
            }
        }
        for bytes in user.claimed.values {
            #expect(other.sent.values.contains(bytes), "\(label): received what was never sent")
        }
        for (id, reports) in Dictionary(
            grouping: end.events.filter { $0.kind == CYRINX_LINK_EVENT_CONNECTION }, by: \.connection)
        {
            let over = reports.filter { $0.state >= CYRINX_LINK_CONNECTION_CLOSED }
            #expect(over.count == 1 && reports.last?.state == over.first?.state, "\(label): connection \(id)")
        }
        #expect(end.events.map(\.sequence) == (1...UInt64(max(1, end.events.count))).map { $0 }, "\(label)")
        #expect(end.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue, "\(label): stopped")
    }

    /// Nothing that was done may leave the two unable to talk: started and then left alone, they connect
    /// again, and a message each way is confirmed.
    private static func checkRecovery(_ pair: LinkVirtualChannel, _ users: [User], _ label: String) {
        for user in users where user.running && user.disconnected {
            user.end.stop()
            user.running = false
        }
        pair.run(seconds: 10)
        for user in users where !user.running {
            user.end.start()
            user.running = true
        }
        let connected = pair.run(seconds: 180) {
            users.forEach { $0.claimNew() }
            return users.allSatisfy { $0.end.snapshot().connection_state == CYRINX_LINK_CONNECTION_ACTIVE }
        }
        #expect(connected, "\(label): did not connect again")
        for user in users {
            let bytes = [UInt8]("after \(user.end.name)".utf8)
            let command = user.end.send(bytes)
            user.sent[command] = bytes
            let confirmed = pair.run(seconds: 120) {
                users.forEach { $0.claimNew() }
                return user.end.events.contains {
                    $0.command == command && $0.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
                }
            }
            #expect(confirmed, "\(label): \(user.end.name) could not send afterwards")
        }
    }

    static let seeds: [UInt64] = {
        let env = ProcessInfo.processInfo.environment
        let from = env["LINK_FROM"].flatMap(UInt64.init) ?? 1
        return Array(from..<(from + (env["LINK_COUNT"].flatMap(UInt64.init) ?? 3)))
    }()

    @Test("Every report is true and complete", arguments: seeds)
    func reportsAreTrue(seed: UInt64) throws {
        var rng = SRX.Rng(state: seed &* 7_919)
        let bearer = seed % 3 == 0 ? CYRINX_LINK_BEARER_MFSK : CYRINX_LINK_BEARER_FRAME
        let pair = try makeLinkPair(
            seed: seed, configureA: { $0.bearer = bearer }, configureB: { $0.bearer = bearer })
        let users = [User(pair.a), User(pair.b)]
        pair.a.start()
        pair.b.start()
        var serial = 0
        var next = 48_000 * 15
        pair.run(seconds: 260) {
            for user in users {
                user.claimNew()
                if user.end.stalled && pair.position >= user.resumeAt { user.end.stalled = false }
                if user.end.speakerStalled && pair.position >= user.speakerAt {
                    user.end.speakerStalled = false
                }
            }
            if pair.position >= next {
                next = pair.position + rng.below(48_000 * 14)
                serial += 1
                Self.act(users[rng.below(2)], &rng, position: pair.position, serial: serial)
                if rng.below(6) == 0 {
                    let lost = pair.position..<(pair.position + rng.below(48_000 * 6))
                    if rng.below(2) == 0 {
                        pair.lostSpansFromA.append(lost)
                    } else {
                        pair.lostSpansFromB.append(lost)
                    }
                }
            }
            return false
        }
        for user in users {
            user.end.stalled = false
            user.end.speakerStalled = false
        }
        pair.run(seconds: 60) {
            users.forEach { $0.claimNew() }
            return false
        }
        Self.checkRecovery(pair, users, "seed \(seed)")
        users.forEach { if $0.running { $0.end.stop() } }
        pair.run(seconds: 15) {
            users.forEach { $0.claimNew() }
            return false
        }
        Self.check(users[0], users[1], "seed \(seed) A")
        Self.check(users[1], users[0], "seed \(seed) B")
    }
}

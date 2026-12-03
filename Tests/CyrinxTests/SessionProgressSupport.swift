import CCyrinx
import Foundation
import Testing

/// The progress and truth properties of reliable delivery, over two engines
/// on `VirtualAir` with independent clocks and with the moments of a
/// transmission kept apart: the engine asks for a frame (enqueue), the sink
/// takes its last sample (TX_DONE, one airtime later), the last sample
/// plays (`outputLatency` after that), the peer's decoder finishes (a
/// delivery delay after that), and the application stops (STOP, which cuts
/// a frame still playing).
///
/// Progress: on a lossless link with both endpoints serviced, enough mailbox
/// room and every delay inside the configured bounds (sink buffering plus
/// decoding within `turn_latency_ticks`), every reliable send the engine
/// admits delivers its exact bytes exactly once and ends receiptConfirmed;
/// a send it cannot carry is refused up front with a reason. Truth, on a
/// lossy link: every transfer ends, no confirmation without a delivery, no
/// delivery twice or out of order, and each message attributed to the
/// connection it came on.
enum Progress {
    struct Run {
        var link: MessageLink?
        var admitted = 0
        var refusedReasons: [UInt32] = []
        var pairingRefused = false
        var createRefused = false
        /// Truth: safety, required everywhere.
        var violations: [String] = []
        /// Progress: lossless only (admitted sends confirmed, delivered once, links kept).
        var progress: [String] = []
        var rounds: [UInt32] = []
        var profile = ""
    }

    /// One endpoint's configuration, drawn independently for each endpoint:
    /// the engine assumes a shared timing profile, and these draws are how
    /// the tests see what happens when two profiles differ.
    static func drawConfig(_ random: inout TestRandom, _ describe: inout String, responder: Bool) -> (
        inout cyrinx_session_config_t
    ) -> Void {
        var lease = UInt64(16 + random.below(113)) * 256  // 4,096 to 32,768
        let frames = UInt32(1 + random.below(16))
        let rounds = UInt32(1 + random.below(16))
        let poll = 1000 + random.below(34_000)
        let control: UInt64 = [3200, 3500, 4000][Int(random.below(3))]
        let bulk: UInt64 = [4500, 5000][Int(random.below(2))]
        if responder {
            // Known limit (#220): a responder whose own lease cannot hold an
            // acknowledgement and a return can never confirm a message, and
            // no field tells its initiator so. Draws stay outside it.
            lease = max(lease, 2 * ((control + 255) / 256 * 256))
        }
        // Half the draws sit just above the shortest timeout create accepts.
        let shortest = max(poll + 2 * (lease + 2000), 3 * (lease + 2000) + control) + 1
        let timeout =
            random.below(2) == 0
            ? shortest + random.below(20_000) : max(shortest, 90_000 + random.below(60_001))
        describe =
            "lease \(lease) frames \(frames) rounds \(rounds) poll \(poll) timeout \(timeout) "
            + "control \(control) bulk \(bulk)"
        return { config in
            config.max_message_bytes = CYRINX_SESSION_MAX_MESSAGE
            config.turn_lease_ticks = lease
            config.frames_per_turn = frames
            config.max_rounds = rounds
            config.idle_poll_ticks = poll
            config.link_timeout_ticks = timeout
            config.control_airtime_ticks = control
            config.bulk_airtime_ticks = bulk
        }
    }

    /// Air settings inside every bound the configurations state: sink
    /// buffering plus the longest decode delay stays 50 ticks under the
    /// 2,000-tick latency bound (the margin covers 300 ppm of clock error).
    static func drawAir(_ air: VirtualAir, _ random: inout TestRandom, lossy: Bool) {
        air.outputLatency = random.below(301)
        air.faults.maxDelay = 1950 - air.outputLatency
        air.faults.minDelay = random.below(air.faults.maxDelay + 1)
        air.bulkAirtime = 4000 + random.below(501)
        air.clocks = (0..<2).map { _ in
            VirtualClock(offset: random.below(1_000_000), ppm: Int64(random.below(601)) - 300)
        }
        if lossy {
            air.faults.lossPerMille = random.below(100)
            air.faults.duplicatePerMille = random.below(50)
            air.faults.corruptPerMille = random.below(50)
            air.blockFaults = BlockLoss.independent(random.below(60))
        }
    }

    static func run(seed: UInt64, lossy: Bool) -> Run {
        var random = TestRandom(state: seed ^ 0x9E06_0000)
        var profiles = ["", ""]
        let initiator = drawConfig(&random, &profiles[0], responder: false)
        let configs = [initiator, drawConfig(&random, &profiles[1], responder: true)]
        guard let link = try? MessageLink(seed: seed, configure: { node, config in configs[node](&config) })
        else { return Run(createRefused: true) }
        var run = Run(link: link)
        drawAir(link.air, &random, lossy: lossy)
        run.profile =
            "[0: \(profiles[0])] [1: \(profiles[1])] air: buffer \(link.air.outputLatency) delay "
            + "\(link.air.faults.minDelay)...\(link.air.faults.maxDelay) bulk \(link.air.bulkAirtime)"
        guard link.establish(limit: 600_000) else {
            let reasons = link.nodes.map { $0.snapshot().connection.reason }
            let timing = CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue
            let everActive = link.air.connectionLog.contains {
                $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
            }
            run.pairingRefused = reasons.contains(timing) && !everActive
            if !run.pairingRefused && !lossy { run.progress.append("never connected: reasons \(reasons)") }
            return run
        }
        var admitted: [[(id: UInt64, bytes: [UInt8])]] = [[], []]
        for node in 0..<2 {
            for index in 0..<(1 + Int(random.below(2))) {
                let bytes = messageBytes(
                    1 + Int(random.below(12_000)), seed: seed &* 7 &+ UInt64(node * 2 + index))
                let sent = link.send(
                    node, bytes, geometry: random.below(2) == 0 ? .desk12 : .desk14, reliable: true)
                if sent.status == CYRINX_STATUS_OK {
                    admitted[node].append((sent.handle, bytes))
                } else {
                    run.refusedReasons.append(sent.reason)
                    if sent.reason == 0 {
                        run.violations.append("node \(node): send refused without a reason")
                    }
                }
            }
        }
        run.admitted = admitted.map(\.count).reduce(0, +)
        link.run(until: link.air.now + 3_000_000) { link.settled }
        link.run(until: link.air.now + 30_000)
        audit(link, admitted, lossy: lossy, &run)
        return run
    }

    /// Admitted sends with no terminal record (truth: every one must end).
    static func unended(_ link: MessageLink, _ node: Int, _ admitted: [(id: UInt64, bytes: [UInt8])])
        -> [String]
    {
        admitted.filter { link.transfer(node, $0.id)?.state != CYRINX_SESSION_TRANSFER_TERMINAL.rawValue }.map
        {
            "node \(node): admitted transfer \($0.id) has no terminal record"
        }
    }

    static func audit(
        _ link: MessageLink, _ admitted: [[(id: UInt64, bytes: [UInt8])]], lossy: Bool, _ run: inout Run
    ) {
        for node in 0..<2 {
            run.violations += link.falseDeliveries(to: node).map { "node \(node): \($0)" }
            run.violations += link.falseReceipts(from: node).map { "node \(node): \($0)" }
            for view in link.nodes[node].transfers() {
                if view.state != CYRINX_SESSION_TRANSFER_TERMINAL.rawValue {
                    run.violations.append("node \(node): transfer \(view.id) never ended")
                }
                if view.direction == CYRINX_SESSION_DIRECTION_INBOUND
                    && view.connection != link.connection[node]
                {
                    run.violations.append(
                        "node \(node): transfer \(view.id) on connection \(view.connection)")
                }
            }
            run.violations += unended(link, node, admitted[node])
            if lossy { continue }
            for message in admitted[node] {
                let view = link.transfer(node, message.id)
                run.rounds.append(view?.rounds ?? 0)
                if view?.outcome != CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED {
                    run.progress.append(
                        "node \(node): \(message.bytes.count) bytes ended \(view?.outcome ?? 0) "
                            + "reason \(view?.reason ?? 0) rounds \(view?.rounds ?? 0)")
                }
            }
            if link.claimed[1 - node] != admitted[node].map(\.bytes) {
                run.progress.append(
                    "node \(1 - node) claimed \(link.claimed[1 - node].count) of \(admitted[node].count)")
            }
            let state = link.nodes[node].snapshot().connection
            if state.state != CYRINX_SESSION_CONNECTION_ACTIVE.rawValue {
                run.progress.append("node \(node): connection ended, reason \(state.reason)")
            }
        }
        if !lossy && !link.air.overlappingFrames(from: link.establishedAt).isEmpty {
            run.violations.append("frames overlapped")
        }
    }
}

/// Boundary orderings: two peers, one lease, two transfers (one each way)
/// and one lost acknowledgement. A baseline run records every timer
/// deadline; each delivery that could land near a deadline of its receiver
/// within the latency bound is then moved to just before, at (before and
/// after that tick's other events) and just after it, one at a time, and in
/// random combinations whose failures are shrunk to the fewest moves.
enum Boundary {
    struct Move: Hashable {
        var frame: Int
        var receiver: Int
        var at: UInt64
        var first: Bool
    }

    struct Outcome {
        var violations: [String]
        var events: Int
    }

    /// Which endpoint loses its first acknowledgement, and the two message sizes.
    struct Scenario: Hashable {
        var lostAckFrom: Int
        var sizes: [Int]
        static let all = [(1, [3000, 2000]), (0, [3000, 2000]), (1, [9000, 500]), (0, [500, 9000])].map {
            Scenario(lostAckFrom: $0.0, sizes: $0.1)
        }
    }

    static func run(
        _ scenario: Scenario, _ moves: [Move], record: ((Int, Int, UInt64) -> Void)? = nil
    ) -> (Outcome, VirtualAir) {
        let link = try! MessageLink(seed: 21)  // swiftlint:disable:this force_try
        _ = link.establish()
        var events = 0
        link.air.afterEvent = { _ in events += 1 }
        var acksDropped = 0
        link.air.dropFrame = { sender, bytes, bulk in
            guard sender == scenario.lostAckFrom, !bulk, wireType(bytes) == 8, acksDropped == 0 else {
                return false
            }
            acksDropped += 1
            return true
        }
        let table = Dictionary(
            moves.map { ($0.frame * 8 + $0.receiver, $0) }, uniquingKeysWith: { first, _ in first })
        let air = link.air
        defer {
            air.deliveryOverride = { _, _ in nil }  // the closures hold the channel
            air.afterEvent = { _ in }
            air.dropFrame = { _, _, _ in false }
        }
        air.deliveryOverride = { index, receiver in
            record?(index, receiver, air.frames[index].end)
            return table[index * 8 + receiver].map { ($0.at, $0.first) }
        }
        let sends = (0..<2).map { ($0, messageBytes(scenario.sizes[$0], seed: UInt64($0 + 1))) }
        let admitted = sends.map { node, bytes in
            [(id: link.send(node, bytes, reliable: true).handle, bytes: bytes)]
        }
        let ordered = [admitted[0], admitted[1]]
        link.run(until: link.air.now + 1_000_000) { link.settled }
        link.run(until: link.air.now + 30_000)
        var progress = Progress.Run(link: link)
        Progress.audit(link, ordered, lossy: false, &progress)
        for node in 0..<2 {
            let view = link.nodes[node].snapshot()
            if view.turns_reclaimed != 0 || view.turn_rejected != 0 {
                progress.violations.append(
                    "node \(node): \(view.turns_reclaimed) reclaimed, \(view.turn_rejected) rejected")
            }
        }
        return (Outcome(violations: progress.violations + progress.progress, events: events), link.air)
    }

    /// Every move of one delivery to a deadline of its receiver within the
    /// latency bound (2,000 ticks after the frame ends).
    /// Moves of one delivery, within the latency bound (2,000 ticks after
    /// its frame ends): to one tick before, onto (before and after that
    /// tick's other events) and one tick after each timer of its receiver
    /// that really fired in the baseline (`timerRaces` counts these), and each
    /// other delivery to the same receiver that lands in that window.
    static func candidates(_ scenario: Scenario) -> (moves: [Move], timerRaces: Int) {
        var deliveries: [Move] = []  // `at`: the frame's end; delay 0, so also the arrival
        let (_, air) = run(scenario, []) {
            deliveries.append(Move(frame: $0, receiver: $1, at: $2, first: false))
        }
        var moves: Set<Move> = []
        func around(_ delivery: Move, _ tick: UInt64) {
            for (at, first) in [(tick - 1, false), (tick, true), (tick, false), (tick + 1, false)]
            where at >= delivery.at {
                moves.insert(Move(frame: delivery.frame, receiver: delivery.receiver, at: at, first: first))
            }
        }
        let inWindow = { (delivery: Move, tick: UInt64) in
            tick > delivery.at && tick + 1 <= delivery.at + 2000
        }
        var timerRaces = 0
        for delivery in deliveries {
            for timer in air.timerLog where timer.node == delivery.receiver && inWindow(delivery, timer.at) {
                around(delivery, timer.at)
                timerRaces += 1
            }
            for other in deliveries
            where other.receiver == delivery.receiver && other.frame != delivery.frame
                && inWindow(delivery, other.at)
            {
                around(delivery, other.at)
            }
        }
        let sorted = moves.sorted {
            ($0.frame, $0.receiver, $0.at, $0.first ? 0 : 1) < (
                $1.frame, $1.receiver, $1.at, $1.first ? 0 : 1
            )
        }
        return (sorted, timerRaces)
    }

    /// The smallest subset of `moves` that still fails (one-at-a-time removal).
    static func shrink(_ scenario: Scenario, _ moves: [Move]) -> [Move] {
        var current = moves
        var changed = true
        while changed {
            changed = false
            for index in current.indices {
                var fewer = current
                fewer.remove(at: index)
                if !run(scenario, fewer).0.violations.isEmpty {
                    current = fewer
                    changed = true
                    break
                }
            }
        }
        return current
    }
}

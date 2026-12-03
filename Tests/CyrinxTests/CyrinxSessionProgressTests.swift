import CCyrinx
import Foundation
import Testing

/// Progress and truth of reliable delivery (SessionProgressSupport.swift).
@Suite struct CyrinxSessionProgressTests {
    struct Counts {
        var runs = 0
        var created = 0
        var paired = 0
        var admitted = 0
        var refused = 0
    }

    /// Lossless, serviced, mailboxes large enough, every delay inside its
    /// bound, configurations drawn independently per endpoint: every
    /// admitted reliable send is confirmed and delivered exactly once.
    @Test(.tags(.manySeeds)) func everyAdmittedReliableSendIsConfirmedOnALosslessLink() {
        var failures: [String] = []
        var counts = Counts()
        var reasons: [UInt32: Int] = [:]
        var rounds: [UInt32: Int] = [:]
        for seed in testSeeds(300) {
            let run = Progress.run(seed: seed, lossy: false)
            counts.runs += 1
            counts.created += run.createRefused ? 0 : 1
            counts.paired += run.pairingRefused ? 1 : 0
            counts.admitted += run.admitted
            counts.refused += run.refusedReasons.count
            run.refusedReasons.forEach { reasons[$0, default: 0] += 1 }
            run.rounds.forEach { rounds[$0, default: 0] += 1 }
            if !run.violations.isEmpty { failures.append("seed \(seed): \(run.profile)") }
            failures += run.violations.map { "seed \(seed): \($0)" }
        }
        print(
            "progress: \(counts.runs) seeds, \(counts.created) created, \(counts.paired) pairings refused, "
                + "\(counts.admitted) sends admitted, \(counts.refused) refused "
                + "\(reasons.sorted { $0.key < $1.key }), rounds \(rounds.sorted { $0.key < $1.key }), "
                + "\(failures.count) violations")
        for failure in failures.prefix(40) { print("progress violation: \(failure)") }
        #expect(counts.admitted > 100)
        withKnownIssue("#220: admitted sends that are not confirmed on a lossless link") {
            #expect(failures.isEmpty)
        }
    }

    /// Lossy: bounded termination, no false confirmation, no duplicate or
    /// reordered delivery, each message on the connection it came on.
    @Test(.tags(.manySeeds)) func aLossyLinkEndsEveryTransferTruthfully() {
        var failures: [String] = []
        var admitted = 0
        for seed in testSeeds(200) {
            let run = Progress.run(seed: seed, lossy: true)
            admitted += run.admitted
            failures += run.violations.map { "seed \(seed): \($0)" }
        }
        for failure in failures.prefix(20) { print("truth violation: \(failure)") }
        #expect(admitted > 100)
        #expect(failures.isEmpty)
    }

    /// Every delivery moved to just before, at and just after each deadline
    /// of its receiver, one at a time; then random combinations of three,
    /// each failure shrunk to the fewest moves that still fail.
    @Test(.tags(.manySeeds)) func boundaryOrderingsKeepProgress() {
        var failing: [(moves: [Boundary.Move], outcome: Boundary.Outcome)] = []
        var total = 0
        var random = TestRandom(state: 0xB0DA)
        for scenario in Boundary.Scenario.all {
            let baseline = Boundary.run(scenario, []).0
            #expect(baseline.violations.isEmpty, "\(scenario) baseline: \(baseline.violations)")
            let candidates = Boundary.candidates(scenario)
            total += candidates.count
            for move in candidates {
                let outcome = Boundary.run(scenario, [move]).0
                if !outcome.violations.isEmpty { failing.append(([move], outcome)) }
            }
            for _ in testSeeds(15) where !candidates.isEmpty {
                let moves = (0..<3).map { _ in candidates[Int(random.below(UInt64(candidates.count)))] }
                if !Boundary.run(scenario, moves).0.violations.isEmpty {
                    let shrunk = Boundary.shrink(scenario, moves)
                    failing.append((shrunk, Boundary.run(scenario, shrunk).0))
                }
            }
        }
        let shortest = failing.min { $0.outcome.events < $1.outcome.events }
        let described = shortest.map {
            "\($0.moves) in \($0.outcome.events) events: \($0.outcome.violations)"
        }
        print("boundary: \(total) single moves, \(failing.count) failing; shortest: \(described ?? "none")")
        #expect(total > 20)
        #expect(failing.isEmpty)
    }
}

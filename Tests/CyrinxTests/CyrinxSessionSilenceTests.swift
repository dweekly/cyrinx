import CCyrinx
import Testing

/// How long an opener that speaks up waits before it takes silence for a loss.
@Suite struct CyrinxSessionSilenceTests {
    /// The last of `delays` stands for all answers after it: each begins that long after the turn was
    /// lent. Then a grant is lost. Returns how long after its end the opener lends the turn again.
    /// With `noise`, the opener is told of a sound that nobody can read right after each of its grants.
    private func wait(delays: [UInt64], noise: Bool = false) throws -> UInt64 {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        var (answers, lost): (Int, UInt64?) = (0, nil)
        link.air.holdBack = { [unowned link] from, bytes, _ in
            guard link.air.now >= quiet.offer - 100 else { return 0 }
            if from == opener, noise {
                let epoch = link.nodes[opener].snapshot().epoch
                link.air.schedule(
                    at: link.air.now + controlAirtimeTicks(0) + 50, node: opener,
                    event: .deliver([], epoch: epoch, airtime: 20))
            }
            guard from != opener, wireType(bytes) == 6 else { return 0 }
            answers += 1
            return delays[min(answers, delays.count) - 1]
        }
        defer { link.air.holdBack = { _, _, _ in 0 } }
        link.run(until: quiet.offer + 400_000) { answers == delays.count + 2 }
        link.run(until: link.air.now + 6_000) { false }
        link.air.holdBack = { _, _, _ in 0 }
        link.air.dropFrame = { [unowned link] from, bytes, _ in
            guard from == opener, wireType(bytes) == 4, lost == nil else { return false }
            lost = link.air.now
            return true
        }
        defer { link.air.dropFrame = { _, _, _ in false } }
        link.run(until: link.air.now + 60_000) {
            let last = link.air.frames.last { $0.sender == opener }
            guard let lost, let last else { return false }
            return last.start > lost
        }
        let ended = try #require(lost)
        let again = try #require(link.air.frames.first { $0.sender == opener && $0.start >= ended })
        return again.start - ended
    }

    /// The bound promised is 2,000 ticks here.
    @Test("A quick peer: half the bound it promised")
    func quick() throws {
        #expect((1_000...1_002).contains(try wait(delays: [0])))
    }

    @Test("A slower peer: a quarter more than it usually takes, never more than the bound")
    func slower() throws {
        #expect((1_125...1_130).contains(try wait(delays: [900])))
        #expect((2_000...2_002).contains(try wait(delays: [1_700])))
    }

    @Test("One slow answer is remembered while quicker ones follow")
    func remembered() throws {
        let wait = try wait(delays: [1_400, 1_400, 100])
        #expect(wait > 1_100 && wait < 1_700, "\(wait)")
    }

    @Test("Noise after a grant is not taken for a quick answer")
    func noise() throws {
        #expect((1_125...1_130).contains(try wait(delays: [900], noise: true)))
    }
}

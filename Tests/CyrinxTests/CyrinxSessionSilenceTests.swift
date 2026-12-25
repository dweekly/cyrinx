import CCyrinx
import Testing

/// How long an opener that speaks up waits before it takes silence for a loss.
@Suite struct CyrinxSessionSilenceTests {
    /// Every answer begins `delays` after the turn was lent, the last of them again and again. Then a grant
    /// is lost. Returns how long after its end the opener lends the turn again.
    private func wait(delays: [UInt64]) throws -> UInt64 {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        var (answers, lost): (Int, UInt64?) = (0, nil)
        link.air.holdBack = { [unowned link] from, bytes, _ in
            guard from != opener, wireType(bytes) == 6, link.air.now >= quiet.offer - 100 else { return 0 }
            answers += 1
            return delays[min(answers, delays.count) - 1]
        }
        defer { link.air.holdBack = { _, _, _ in 0 } }
        link.run(until: quiet.offer + 400_000) { answers == max(delays.count, 3) }
        link.run(until: link.air.now + 6_000) { false }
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

    @Test("A quick peer: half the bound it promised")
    func quick() throws {
        #expect((1_000...1_002).contains(try wait(delays: [0])))
    }

    /// Sound is noticed 200 ticks after it begins: 1,200 in all, and a quarter more.
    /// The bound here is 2,000.
    @Test("A slower peer: a quarter more than it usually takes, never more than the bound")
    func slower() throws {
        #expect((1_500...1_505).contains(try wait(delays: [1_000])))
        #expect((2_000...2_002).contains(try wait(delays: [1_600])))
    }

    @Test("One slow answer is remembered while quicker ones follow")
    func remembered() throws {
        let wait = try wait(delays: [1_000, 1_000, 300])
        #expect(wait > 1_300 && wait < 1_500, "\(wait)")
    }
}

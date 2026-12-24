import CStreamRxDiagnostics
import Testing

/// Which bulk signal the receiving device asks for and which length the sending one picks
/// (cyrinx_bulk_choice.h).
@Suite struct CyrinxBulkChoiceTests {
    static let sturdy = false
    static let dense = true

    /// Whether the dense signal is asked for in each round, when a dense frame keeps `share` of its blocks.
    static func asked(_ heard: [Double], share: [Double]) -> [Bool] {
        var asked = [Bool](repeating: false, count: heard.count)
        cyrinx_test_bulk_choice(heard, share, UInt32(heard.count), &asked)
        return asked
    }

    @Test func aGoodPathGetsTheDenseSignalAndAPoorOneDoesNot() {
        #expect(Self.asked([20, 20], share: [1, 1]) == [Self.dense, Self.dense])
        #expect(Self.asked([5, 5], share: [1, 1]) == [Self.sturdy, Self.sturdy])
        // It follows a path that changes.
        #expect(Self.asked([20, 5, 20], share: [1, 1, 1]) == [Self.dense, Self.sturdy, Self.dense])
    }

    @Test func withoutAMeasurementItStaysSturdy() {
        let heard = [Double.nan, .infinity, -.infinity]
        #expect(Self.asked(heard, share: [1, 1, 1]) == [Self.sturdy, Self.sturdy, Self.sturdy])
    }

    /// A path that measures well and loses dense frames goes back to the sturdy signal, and later
    /// tries the dense one again.
    @Test func lostFramesOutweighTheMeasurement() {
        let rounds = 40
        let asked = Self.asked(
            [Double](repeating: 18, count: rounds), share: [Double](repeating: 0.2, count: rounds))
        #expect(asked[0] == Self.dense && asked[1] == Self.sturdy)
        let dense = asked.filter { $0 == Self.dense }.count
        #expect(dense >= 2 && dense <= rounds / 4, "asked for the dense signal \(dense) times of \(rounds)")
    }

    /// However good the path looks, dense frames that bring nothing lead back to the sturdy signal.
    @Test func noMeasurementHoldsOutAgainstLostFrames() {
        let asked = Self.asked([Double](repeating: 28, count: 3), share: [0, 0, 0])
        #expect(asked == [Self.dense, Self.dense, Self.sturdy])
    }

    /// Nor does a long run of whole frames before them.
    @Test(arguments: [1, 5, 25, 60])
    func twoLostFramesInARowOutweighEarlierSuccesses(whole: Int) {
        let share = [Double](repeating: 1, count: whole) + [0, 0, 1]
        let asked = Self.asked([Double](repeating: 28, count: share.count), share: share)
        #expect(asked.dropLast().allSatisfy { $0 == Self.dense } && asked.last == Self.sturdy)
    }

    /// Whole sturdy frames earn the dense signal a try on most paths, but not on one this poor.
    @Test func successOnAVeryPoorPathEarnsNothing() {
        let rounds = 200
        let whole = [Double](repeating: 1, count: rounds)
        #expect(!Self.asked([Double](repeating: 2.9, count: rounds), share: whole).contains(Self.dense))
        #expect(Self.asked([Double](repeating: 3.1, count: rounds), share: whole).contains(Self.dense))
    }

    @Test func aMeasurementHoveringAtTheThresholdDoesNotFlap() {
        // Dense frames of which half arrives teach nothing, so only the measurement speaks.
        let asked = Self.asked([15.1, 14.1, 15.1, 14.1, 13], share: [0.6, 0.6, 0.6, 0.6, 0.6])
        #expect(asked == [Self.dense, Self.dense, Self.dense, Self.dense, Self.sturdy])
    }

    /// More than half a dense frame is worth more than a whole sturdy one.
    @Test func aPartlyReadDenseFrameIsNoReasonToStepDown() {
        #expect(Self.asked([16, 16, 16], share: [0.6, 0.6, 0.6]) == [Self.dense, Self.dense, Self.dense])
    }

    /// A path a little under the threshold that keeps delivering earns a try.
    @Test func successEarnsATry() {
        let asked = Self.asked([Double](repeating: 14, count: 6), share: [Double](repeating: 1, count: 6))
        #expect(asked.first == Self.sturdy && asked.last == Self.dense)
    }

    /// The profile picked is the one that ends soonest: up to two short frames beat a long one.
    @Test(arguments: [false, true])
    func theSenderPicksTheLengthThatEndsSoonest(dense: Bool) throws {
        let short = try #require(SRX.profile(dense ? 18 : 17))
        let long = try #require(SRX.profile(dense ? 16 : 14))
        let shortSize = try #require(C3V2.sizes(short))
        let longSize = try #require(C3V2.sizes(long))
        let pause = 9_600
        for blocks in 1...100 {
            let shorts = (blocks + shortSize.blocks - 1) / shortSize.blocks
            let longs = (blocks + longSize.blocks - 1) / longSize.blocks
            for frames in 1...4 where shorts <= frames || longs <= frames {
                let shortTime = shorts * (shortSize.frameSamples + pause)
                let longTime = longs * (longSize.frameSamples + pause)
                let picked = cyrinx_test_bulk_choice_profile(dense, UInt32(blocks), UInt32(frames))
                if blocks <= longSize.blocks {
                    let useShort = shorts <= frames && shortTime < longTime
                    #expect(picked == (useShort ? short.id : long.id), "\(blocks) blocks, \(frames) frames")
                } else {
                    #expect(picked == long.id)
                }
            }
        }
    }
}

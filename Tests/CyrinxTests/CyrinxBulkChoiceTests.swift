import CStreamRxDiagnostics
import Testing

/// Which bulk signal the receiving device asks for (cyrinx_bulk_choice.h).
@Suite struct CyrinxBulkChoiceTests {
    static let robust: UInt32 = 14
    static let dense: UInt32 = 16

    /// The profile asked for in each round, when a dense frame keeps `share` of its blocks.
    static func asked(_ heard: [Double], share: [Double]) -> [UInt32] {
        var profiles = [UInt32](repeating: 0, count: heard.count)
        cyrinx_test_bulk_choice(heard, share, UInt32(heard.count), &profiles)
        return profiles
    }

    @Test func aGoodPathGetsTheDenseSignalAndAPoorOneDoesNot() {
        #expect(Self.asked([20, 20], share: [1, 1]) == [Self.dense, Self.dense])
        #expect(Self.asked([5, 5], share: [1, 1]) == [Self.robust, Self.robust])
        // It follows a path that changes.
        #expect(Self.asked([20, 5, 20], share: [1, 1, 1]) == [Self.dense, Self.robust, Self.dense])
    }

    @Test func withoutAMeasurementItStaysRobust() {
        let heard = [Double.nan, .infinity, -.infinity]
        #expect(Self.asked(heard, share: [1, 1, 1]) == [Self.robust, Self.robust, Self.robust])
    }

    /// A path that measures well and loses dense frames goes back to the robust signal, and later
    /// tries the dense one again.
    @Test func lostFramesOutweighTheMeasurement() {
        let rounds = 40
        let asked = Self.asked(
            [Double](repeating: 18, count: rounds), share: [Double](repeating: 0.2, count: rounds))
        #expect(asked[0] == Self.dense && asked[1] == Self.robust)
        let dense = asked.filter { $0 == Self.dense }.count
        #expect(dense >= 2 && dense <= rounds / 4, "asked for the dense signal \(dense) times of \(rounds)")
    }

    /// More than half a dense frame is worth more than a whole robust one.
    @Test func aPartlyReadDenseFrameIsNoReasonToStepDown() {
        #expect(Self.asked([16, 16, 16], share: [0.6, 0.6, 0.6]) == [Self.dense, Self.dense, Self.dense])
    }

    /// A path a little under the threshold that keeps delivering earns a try.
    @Test func successEarnsATry() {
        let asked = Self.asked([Double](repeating: 14, count: 6), share: [Double](repeating: 1, count: 6))
        #expect(asked.first == Self.robust && asked.last == Self.dense)
    }
}

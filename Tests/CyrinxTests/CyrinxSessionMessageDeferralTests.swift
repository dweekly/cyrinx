import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// The partial-turn deferral counts a message's later rounds at what a full
/// turn of this endpoint carries, which for a responder is its own lease
/// (less an announcement and a return), not frames_per_turn.
@Suite struct CyrinxSessionMessageDeferralTests {
    /// A responder whose lease carries three frames (frames_per_turn is four),
    /// two rounds. A three-frame message is cancelled after its first frame,
    /// with its second on the air: the rest of the turn holds one frame. The
    /// next message needs five: one now and three in its last round would
    /// leave it short, so it waits for a fresh turn, where two rounds of three
    /// frames finish it.
    @Test func aResponderCountsItsLaterRoundsAtWhatItsLeaseCarries() throws {
        let link = try MessageLink(seed: 108) { _, config in
            config.turn_lease_ticks = 23808  // 93 units: three frames
            config.max_rounds = 2
        }
        #expect(link.establish())
        let first = link.send(1, messageBytes(3 * 11 * 248, seed: 8))
        link.run(until: link.air.now + 100_000) { (link.transfer(1, first.handle)?.segments_done ?? 0) > 0 }
        link.air.command(1, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = first.handle }
        let second = messageBytes(6 * 11 * 248, seed: 7)
        let sent = link.send(1, second)
        #expect(sent.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 600_000) { link.transfer(1, sent.handle)?.state == terminal }
        let view = try #require(link.transfer(1, sent.handle))
        #expect(view.outcome == CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE, "reason \(view.reason)")
        link.run(until: link.air.now + 50_000) { link.claimed[0].last == second }
        #expect(link.claimed[0].last == second)
    }
}
